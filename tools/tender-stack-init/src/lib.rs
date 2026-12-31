//! Spec: specs/deployment-and-bootstrap.md: `tender-stack init`, a pure core and the thin effects around it.

pub mod app;
pub mod cli;
pub mod detect;
pub mod json;
pub mod model;
pub mod next_steps;
pub mod prompt;
pub mod render;
pub mod scaffold;
pub mod validate;

#[cfg(test)]
mod test_dir;
