// Copyright (C) 2026 Red Hat, Inc.
// SPDX-License-Identifier: Apache-2.0

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail, ensure};
use clap::Parser;
use minijinja::{Environment, Error, ErrorKind, Template, UndefinedBehavior, context};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::Value;

const ADDONS_DIR: &str = "addons";
const ADDON_MANIFEST_FILE: &str = "addon.yaml";
const BUILD_RECIPE_FILE: &str = "build.yaml";
const INSTALLER_FILE: &str = "install.sh";
const ADDON_SCHEMA_PATH: &str = "schemas/addon.schema.json";
const BUILD_SCHEMA_PATH: &str = "schemas/build.schema.json";
const IMAGE_CATALOG_PATH: &str = "catalog/images.yaml";
const TOOL_CATALOG_PATH: &str = "catalog/tools.yaml";

const CONTAINERFILE_NAME: &str = "Containerfile";
const BUILD_INFO_DIR: &str = "/usr/local/share/openshell-build-image-addons";
const TEMPLATE: &str = include_str!("../templates/Containerfile.j2");
const INSTALLER_PATH: &str = "/tmp/install.sh";
const ADDON_VERSION: &str = "ADDON_VERSION";

const OCI_TITLE_LABEL: &str = "org.opencontainers.image.title";
const OCI_DESCRIPTION_LABEL: &str = "org.opencontainers.image.description";
const OCI_VERSION_LABEL: &str = "org.opencontainers.image.version";
const ADDON_NAME_LABEL: &str = "ai.openkaiden.addon.name";
const ADDON_CATEGORY_LABEL: &str = "ai.openkaiden.addon.category";

#[derive(Parser)]
#[command(about = "Generate Containerfiles from addon build recipes")]
struct Cli {
    /// Repository checkout containing addons, catalogs, and schemas.
    #[arg(long, default_value = ".")]
    repo_root: PathBuf,

    /// Directory in which to write the addon-relative Containerfile paths.
    #[arg(long)]
    output_dir: PathBuf,

    /// Generate only this addon, identified as category/name.
    #[arg(long)]
    addon: Option<String>,
}

#[derive(Deserialize)]
struct Recipe {
    #[serde(flatten)]
    builder: Builder,
    #[serde(default)]
    variants: BTreeMap<String, Builder>,
    #[serde(default)]
    runtime: Runtime,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Builder {
    from: Option<String>,
    packages: Option<Vec<String>>,
    tools: Option<Vec<String>>,
    env: BTreeMap<String, String>,
    #[serde(rename = "install_args")]
    install_args: Option<Vec<String>>,
    extra_steps: Vec<String>,
}

#[derive(Default, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase")]
struct Runtime {
    env: BTreeMap<String, String>,
    extra_steps: Vec<String>,
}

#[derive(Deserialize)]
struct Addon {
    metadata: Metadata,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Metadata {
    display_name: String,
    description: String,
    version: String,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Image {
    image: String,
    package_manager: PackageManager,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum PackageManager {
    Apk,
    Apt,
    Dnf,
}

#[derive(Deserialize, Serialize)]
struct Tool {
    #[serde(default)]
    env: BTreeMap<String, String>,
    instructions: Vec<String>,
}

struct Catalogs {
    images: BTreeMap<String, Image>,
    tools: BTreeMap<String, Tool>,
}

#[derive(Serialize)]
struct Installer<'a> {
    copy: [&'a str; 2],
    command: Vec<&'a str>,
}

struct BuildPaths<'a> {
    recipe: &'a str,
    installer: Option<&'a str>,
    containerfile_copy: [&'a str; 2],
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let files = generate(&cli.repo_root, cli.addon.as_deref())?;
    for (relative_path, content) in files {
        let path = cli.output_dir.join(relative_path);
        let parent = path.parent().context("Containerfile path has no parent")?;
        fs::create_dir_all(parent).with_context(|| format!("create {}", parent.display()))?;
        fs::write(&path, content).with_context(|| format!("write {}", path.display()))?;
        println!("{}", path.display());
    }
    Ok(())
}

fn generate(root: &Path, selected: Option<&str>) -> Result<BTreeMap<PathBuf, String>> {
    let build_schema = read_schema(&root.join(BUILD_SCHEMA_PATH))?;
    let addon_schema = read_schema(&root.join(ADDON_SCHEMA_PATH))?;
    let catalogs = Catalogs {
        images: read_yaml(&root.join(IMAGE_CATALOG_PATH), None)?,
        tools: read_yaml(&root.join(TOOL_CATALOG_PATH), None)?,
    };
    let env = template_environment()?;
    let template = env.get_template(CONTAINERFILE_NAME)?;

    let addons = root.join(ADDONS_DIR);
    let mut output = BTreeMap::new();
    for category in directories(&addons)? {
        for directory in directories(&addons.join(&category))? {
            let name = format!("{category}/{directory}");
            let path = format!("{ADDONS_DIR}/{name}");
            let recipe_path = format!("{path}/{BUILD_RECIPE_FILE}");
            if selected.is_some_and(|selected| selected != name)
                || !root.join(&recipe_path).try_exists()?
            {
                continue;
            }
            let mut recipe: Recipe = read_yaml(&root.join(&recipe_path), Some(&build_schema))?;
            let addon: Addon = read_yaml(
                &root.join(format!("{path}/{ADDON_MANIFEST_FILE}")),
                Some(&addon_schema),
            )?;
            ensure!(
                !recipe.builder.env.contains_key(ADDON_VERSION)
                    && recipe
                        .variants
                        .values()
                        .all(|variant| !variant.env.contains_key(ADDON_VERSION)),
                "{recipe_path}: {ADDON_VERSION} is supplied by {ADDON_MANIFEST_FILE}"
            );
            recipe
                .builder
                .env
                .insert(ADDON_VERSION.to_owned(), addon.metadata.version.clone());
            let labels = [
                (OCI_TITLE_LABEL, addon.metadata.display_name.as_str()),
                (OCI_DESCRIPTION_LABEL, addon.metadata.description.as_str()),
                (OCI_VERSION_LABEL, addon.metadata.version.as_str()),
                (ADDON_NAME_LABEL, directory.as_str()),
                (ADDON_CATEGORY_LABEL, category.as_str()),
            ];

            let default_variant = Builder::default();
            let variants: Vec<_> = if recipe.variants.is_empty() {
                vec![(CONTAINERFILE_NAME.to_owned(), &default_variant)]
            } else {
                recipe
                    .variants
                    .iter()
                    .map(|(libc, variant)| (format!("{CONTAINERFILE_NAME}.{libc}"), variant))
                    .collect()
            };
            let install_path = format!("{path}/{INSTALLER_FILE}");
            let installer_source = match fs::metadata(root.join(&install_path)) {
                Ok(metadata) if metadata.is_file() => Some(install_path.as_str()),
                Ok(_) => bail!("{install_path} must be a file"),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
                Err(error) => return Err(error).with_context(|| format!("inspect {install_path}")),
            };
            let embedded_path = format!("{BUILD_INFO_DIR}/{directory}/{CONTAINERFILE_NAME}");
            for (filename, variant) in variants {
                let relative_path = Path::new(&path).join(filename);
                let source = relative_path
                    .to_str()
                    .context("invalid Containerfile path")?;
                let content = render_variant(
                    &template,
                    &recipe,
                    variant,
                    &catalogs,
                    &labels,
                    BuildPaths {
                        recipe: &recipe_path,
                        installer: installer_source,
                        containerfile_copy: [source, &embedded_path],
                    },
                )
                .with_context(|| {
                    format!("render {} from {recipe_path}", relative_path.display())
                })?;
                output.insert(relative_path, content);
            }
        }
    }
    ensure!(
        !output.is_empty(),
        "no build recipes found for {}",
        selected.unwrap_or("any addon")
    );
    Ok(output)
}

fn template_environment() -> Result<Environment<'static>> {
    let mut env = Environment::new();
    env.set_undefined_behavior(UndefinedBehavior::Strict);
    env.set_trim_blocks(true);
    env.set_lstrip_blocks(true);
    env.set_keep_trailing_newline(true);
    env.add_filter("assignment", assignment);
    env.add_filter("shell_quote", shell_quote);
    env.add_template(CONTAINERFILE_NAME, TEMPLATE)?;
    Ok(env)
}

fn render_variant(
    template: &Template<'_, '_>,
    recipe: &Recipe,
    variant: &Builder,
    catalogs: &Catalogs,
    labels: &[(&str, &str)],
    paths: BuildPaths<'_>,
) -> Result<String> {
    let common = &recipe.builder;
    let from = variant
        .from
        .as_ref()
        .or(common.from.as_ref())
        .context("missing builder image")?;
    let image = catalogs
        .images
        .get(from)
        .with_context(|| format!("unknown builder image {from:?} in {IMAGE_CATALOG_PATH}"))?;
    ensure!(
        !image.image.is_empty() && !image.image.contains(char::is_whitespace),
        "invalid image reference in {IMAGE_CATALOG_PATH} for {from:?}"
    );
    let packages = variant.packages.as_deref().or(common.packages.as_deref());
    let tool_names = variant.tools.as_deref().or(common.tools.as_deref());
    let selected_tools = tool_names
        .unwrap_or_default()
        .iter()
        .map(|tool| {
            catalogs
                .tools
                .get(tool)
                .with_context(|| format!("unknown tool {tool:?} in {TOOL_CATALOG_PATH}"))
        })
        .collect::<Result<Vec<_>>>()?;
    ensure!(
        selected_tools
            .iter()
            .all(|tool| !tool.env.contains_key(ADDON_VERSION)),
        "tool environment cannot set {ADDON_VERSION}"
    );
    let env: BTreeMap<_, _> = common.env.iter().chain(&variant.env).collect();
    let install_args = variant
        .install_args
        .as_deref()
        .or(common.install_args.as_deref())
        .unwrap_or_default();
    ensure!(
        !install_args.iter().any(|arg| arg.contains('\0')),
        "install_args cannot contain NUL"
    );
    let installer = match paths.installer {
        Some(source) => Some(Installer {
            copy: [source, INSTALLER_PATH],
            command: std::iter::once(INSTALLER_PATH)
                .chain(install_args.iter().map(String::as_str))
                .collect(),
        }),
        None if install_args.is_empty() => None,
        None => bail!("install_args requires {INSTALLER_FILE}"),
    };
    Ok(template.render(context! {
        recipe_path => paths.recipe,
        containerfile_copy => paths.containerfile_copy,
        image,
        packages => packages.unwrap_or_default(),
        tools => selected_tools,
        env,
        installer,
        extra_steps => common.extra_steps.iter().chain(&variant.extra_steps).collect::<Vec<_>>(),
        runtime => &recipe.runtime,
        labels,
    })?)
}

fn directories(path: &Path) -> Result<Vec<String>> {
    let mut names = Vec::new();
    for entry in fs::read_dir(path).with_context(|| format!("read {}", path.display()))? {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            let name = entry.file_name().into_string().map_err(|name| {
                anyhow::anyhow!(
                    "directory name in {} is not UTF-8: {name:?}",
                    path.display()
                )
            })?;
            names.push(name);
        }
    }
    names.sort();
    Ok(names)
}

fn read_schema(path: &Path) -> Result<jsonschema::Validator> {
    let read = || -> Result<_> {
        let schema = serde_json::from_slice(&fs::read(path)?)?;
        Ok(jsonschema::validator_for(&schema)?)
    };
    read().with_context(|| format!("load schema {}", path.display()))
}

fn read_yaml<T: DeserializeOwned>(
    path: &Path,
    schema: Option<&jsonschema::Validator>,
) -> Result<T> {
    let read = || -> Result<T> {
        let document: Value = serde_saphyr::from_str(&fs::read_to_string(path)?)?;
        if let Some(schema) = schema
            && let Err(error) = schema.validate(&document)
        {
            bail!("{}: {error}", error.instance_path());
        }
        Ok(serde_json::from_value(document)?)
    };
    read().with_context(|| format!("read {}", path.display()))
}

fn assignment(name: &str, value: &str) -> Result<String, Error> {
    if name.is_empty()
        || !name
            .bytes()
            .all(|ch| ch.is_ascii_alphanumeric() || b"_.-".contains(&ch))
    {
        return Err(Error::new(
            ErrorKind::InvalidOperation,
            format!("invalid assignment name {name:?}"),
        ));
    }
    if value.contains(['\r', '\n', '\0']) {
        return Err(Error::new(
            ErrorKind::InvalidOperation,
            format!("{name} must fit on one line and cannot contain NUL"),
        ));
    }
    let mut quoted = format!("{name}=\"");
    for ch in value.chars() {
        if matches!(ch, '\\' | '"' | '$') {
            quoted.push('\\');
        }
        quoted.push(ch);
    }
    quoted.push('"');
    Ok(quoted)
}

fn shell_quote(package: &str) -> Result<String, Error> {
    if package.contains(['\r', '\n', '\0']) {
        return Err(Error::new(
            ErrorKind::InvalidOperation,
            "package names must fit on one line and cannot contain NUL",
        ));
    }
    shlex::try_quote(package)
        .map(|package| package.into_owned())
        .map_err(|error| Error::new(ErrorKind::InvalidOperation, error.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn variant_overrides_lists_and_merges_environment_and_steps() -> Result<()> {
        let recipe: Recipe = serde_saphyr::from_str(
            r#"
from: alpine
packages: [unused]
tools: [unused]
env: { KEEP: persistent, CHANGE: old }
install_args: [unused]
extraSteps: [RUN common-step]
variants:
  glibc:
    packages: []
    tools: [shared]
    env: { CHANGE: new }
    install_args: ["", 'two words', '$HOME', "line\nbreak"]
    extraSteps: [RUN variant-step]
runtime:
  extraSteps: [RUN runtime-step]
  env: { PATH: /usr/local/bin }
"#,
        )?;
        let catalogs = Catalogs {
            images: serde_saphyr::from_str("alpine: {image: alpine, packageManager: apk}")?,
            tools: serde_saphyr::from_str(
                "shared: {env: {TOOL: shared}, instructions: [RUN tool-step]}",
            )?,
        };
        let env = template_environment()?;
        let recipe_path = format!("{ADDONS_DIR}/devtools/example/{BUILD_RECIPE_FILE}");
        let installer_source = format!("{ADDONS_DIR}/devtools/example/{INSTALLER_FILE}");
        let output = render_variant(
            &env.get_template(CONTAINERFILE_NAME)?,
            &recipe,
            &recipe.variants["glibc"],
            &catalogs,
            &[(OCI_TITLE_LABEL, "Example")],
            BuildPaths {
                recipe: &recipe_path,
                installer: Some(&installer_source),
                containerfile_copy: [
                    "addons/devtools/example/Containerfile.glibc",
                    "/usr/local/share/openshell-build-image-addons/example/Containerfile",
                ],
            },
        )?;
        let instructions: Vec<_> = output
            .lines()
            .filter(|line| !line.is_empty() && !line.starts_with('#'))
            .collect();
        assert_eq!(
            instructions,
            [
                "FROM alpine AS builder",
                "ENV CHANGE=\"new\"",
                "ENV KEEP=\"persistent\"",
                "USER root",
                "ENV TOOL=\"shared\"",
                "RUN tool-step",
                "USER 65532",
                r#"COPY --chmod=0755 ["addons/devtools/example/install.sh","/tmp/install.sh"]"#,
                r#"RUN ["/tmp/install.sh","","two words","$HOME","line\nbreak"]"#,
                "RUN common-step",
                "RUN variant-step",
                "FROM scratch",
                "COPY --from=builder /tmp/rootfs/ /",
                "RUN runtime-step",
                r#"COPY --chmod=0644 ["addons/devtools/example/Containerfile.glibc","/usr/local/share/openshell-build-image-addons/example/Containerfile"]"#,
                "ENV PATH=\"/usr/local/bin\"",
                "LABEL org.opencontainers.image.title=\"Example\"",
            ]
        );
        Ok(())
    }

    #[test]
    fn quotes_literal_containerfile_assignments() -> Result<()> {
        assert_eq!(
            assignment("EXAMPLE", r#"two words "quoted" $HOME \ "#)?,
            r#"EXAMPLE="two words \"quoted\" \$HOME \\ ""#,
        );
        assert!(assignment("EXAMPLE", "first\nsecond").is_err());
        Ok(())
    }
}
