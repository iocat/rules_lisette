//! lis_typedef: writes the `.d.lis` typedef of one Lisette package from its
//! sources. One invocation is one Go package: every file named on the command
//! line is taken to be in the same package, wherever it lives on disk.
//!
//! Parsing, lexing and printing are the compiler's own (`lisette-syntax` and
//! `lisette-format`). This file only chooses what to keep and how to spell it;
//! the spelling rules are in docs/naming.md.

mod extract;

use std::path::PathBuf;
use std::process::ExitCode;

const USAGE: &str = "\
usage: lis_typedef [options] <file.lis>...

Writes the typedef of the one Lisette package made of the given files.
Files ending in .test.lis are skipped.

options:
  -o, --output <path>     write the typedef here (default: standard output)
      --allow-incompatible
                          report declarations a consumer cannot link against
                          as warnings, and write the typedef anyway
      --check             do everything but write the typedef
      --imports           write no typedef: print the imports of each file,
                          one `<file>\t<import>` line each, as the compiler's
                          parser reads them. Exit status 3 if a file has a
                          syntax error. For tools that work out
                          dependencies, such as the Gazelle extension.
  -h, --help              show this text";

struct Options {
    output: Option<PathBuf>,
    allow_incompatible: bool,
    check_only: bool,
    imports: bool,
    files: Vec<PathBuf>,
}

fn parse_arguments() -> Result<Options, String> {
    let mut options = Options {
        output: None,
        allow_incompatible: false,
        check_only: false,
        imports: false,
        files: Vec::new(),
    };
    let mut arguments = std::env::args_os().skip(1);
    let mut only_files = false;
    while let Some(argument) = arguments.next() {
        let text = argument.to_string_lossy();
        if only_files || !text.starts_with('-') {
            options.files.push(PathBuf::from(argument));
            continue;
        }
        match text.as_ref() {
            "--" => only_files = true,
            "-o" | "--output" => {
                let path = arguments
                    .next()
                    .ok_or_else(|| format!("{text} needs a path"))?;
                options.output = Some(PathBuf::from(path));
            }
            "--allow-incompatible" => options.allow_incompatible = true,
            "--check" => options.check_only = true,
            "--imports" => options.imports = true,
            "-h" | "--help" => {
                println!("{USAGE}");
                std::process::exit(0);
            }
            other => match other.strip_prefix("--output=") {
                Some(path) => options.output = Some(PathBuf::from(path)),
                None => return Err(format!("unknown option {other}")),
            },
        }
    }
    Ok(options)
}

/// `--imports`: every file named is read, test files too; what to do with a
/// file is the caller's business. The parser gives nothing for a file with a
/// syntax error, so such a file is named on standard error and the exit
/// status is 3: the imports printed are then not the whole truth, and a
/// caller should leave what it knew about the package alone.
fn print_imports(files: &[PathBuf]) -> ExitCode {
    let mut out = String::new();
    let mut failed = false;
    for path in files {
        let text = match std::fs::read_to_string(path) {
            Ok(text) => text,
            Err(error) => {
                eprintln!("lis_typedef: {}: {error}", path.display());
                return ExitCode::from(2);
            }
        };
        let (imports, errors) = extract::imports(&text);
        if let Some(error) = errors.first() {
            eprintln!("lis_typedef: {}: {error}", path.display());
            failed = true;
        }
        for import in imports {
            out.push_str(&format!("{}\t{import}\n", path.display()));
        }
    }
    print!("{out}");
    if failed {
        ExitCode::from(3)
    } else {
        ExitCode::SUCCESS
    }
}

fn main() -> ExitCode {
    let options = match parse_arguments() {
        Ok(options) => options,
        Err(message) => {
            eprintln!("lis_typedef: {message}\n\n{USAGE}");
            return ExitCode::from(2);
        }
    };

    if options.imports {
        return print_imports(&options.files);
    }

    let mut sources = Vec::new();
    for path in &options.files {
        let name = path
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_default();
        if name.ends_with(".test.lis") {
            continue;
        }
        if !name.ends_with(".lis") || name.ends_with(".d.lis") {
            eprintln!(
                "lis_typedef: {}: not a Lisette source file (want .lis)",
                path.display()
            );
            return ExitCode::from(2);
        }
        match std::fs::read_to_string(path) {
            Ok(text) => sources.push(extract::Source {
                path: path.display().to_string(),
                name,
                text,
            }),
            Err(error) => {
                eprintln!("lis_typedef: {}: {error}", path.display());
                return ExitCode::from(2);
            }
        }
    }
    if sources.is_empty() {
        eprintln!("lis_typedef: no source files\n\n{USAGE}");
        return ExitCode::from(2);
    }

    let outcome = extract::extract(sources);
    for warning in &outcome.warnings {
        eprintln!("{warning}");
    }
    let blocking = outcome.errors.len()
        + if options.allow_incompatible {
            0
        } else {
            outcome.incompatible.len()
        };
    for error in &outcome.errors {
        eprintln!("{error}");
    }
    for problem in &outcome.incompatible {
        let level = if options.allow_incompatible {
            "warning"
        } else {
            "error"
        };
        eprintln!("{}", problem.replacen("{level}", level, 1));
    }
    if blocking > 0 {
        if !options.allow_incompatible && !outcome.incompatible.is_empty() {
            eprintln!(
                "lis_typedef: {} declaration(s) a consumer cannot link against; \
                 see docs/naming.md, or pass --allow-incompatible to write the typedef anyway",
                outcome.incompatible.len()
            );
        }
        return ExitCode::from(1);
    }
    let Some(typedef) = outcome.typedef else {
        eprintln!("lis_typedef: no typedef was produced");
        return ExitCode::from(1);
    };
    if options.check_only {
        return ExitCode::SUCCESS;
    }
    match &options.output {
        None => print!("{typedef}"),
        Some(path) => {
            if let Err(error) = std::fs::write(path, &typedef) {
                eprintln!("lis_typedef: {}: {error}", path.display());
                return ExitCode::from(2);
            }
        }
    }
    ExitCode::SUCCESS
}
