#![forbid(unsafe_code)]

mod audio;
mod cloud;
mod compare;
mod host;
#[cfg(feature = "local")]
mod local;
mod meeting;
mod turn;

use std::env;
use std::error::Error;
use std::process::ExitCode;

type Outcome = Result<(), Box<dyn Error>>;
type Scenario = fn() -> Outcome;

const SCENARIOS: &[(&str, &str, Scenario)] = &[
    ("turn", "viky-core", turn::run),
    ("audio", "viky-audio", audio::run),
    ("cloud", "viky-stt", cloud::run),
    ("meeting", "viky-meeting", meeting::run),
];

fn main() -> ExitCode {
    let arguments: Vec<String> = env::args().skip(1).collect();
    #[cfg(feature = "local")]
    if let [scenario, directory] = arguments.as_slice()
        && scenario == "local"
    {
        return report("local", "viky-local", || {
            local::run(std::path::Path::new(directory))
        });
    }

    let [requested] = arguments.as_slice() else {
        return refuse("expected exactly one scenario");
    };
    if requested == "compare" {
        return report("compare", "viky-core", compare::run);
    }
    let Some((name, implementation, run)) = SCENARIOS.iter().find(|(name, _, _)| name == requested)
    else {
        return refuse(&format!("unknown scenario {requested:?}"));
    };
    report(name, implementation, run)
}

fn report(name: &str, implementation: &str, run: impl FnOnce() -> Outcome) -> ExitCode {
    println!("scenario={name} implementation={implementation}");
    match run() {
        Ok(()) => {
            println!("PASS {name}");
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("FAIL {name}: {error}");
            ExitCode::FAILURE
        }
    }
}

fn refuse(reason: &str) -> ExitCode {
    let known: Vec<&str> = SCENARIOS.iter().map(|(name, _, _)| *name).collect();
    let local = if cfg!(feature = "local") {
        ", local <fixture-directory>"
    } else {
        ""
    };
    eprintln!(
        "{reason}\nusage: viky-cli <scenario>\nscenarios: {}\noptional: compare{local}",
        known.join(", ")
    );
    ExitCode::from(2)
}
