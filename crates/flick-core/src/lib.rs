//! Shared media types and helpers for naming videos, sizing their display,
//! scanning folders, and reading and writing playlist files.

#![cfg_attr(
    not(test),
    warn(clippy::print_stdout, clippy::print_stderr, clippy::exit)
)]

pub mod library;
pub mod playlist;
pub mod presentation;
