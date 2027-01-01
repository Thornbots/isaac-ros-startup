// Copyright 2026 Thornbots
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

//! Prints an ONNX model's input size as WIDTHxHEIGHT. Exit 1: not an ONNX file, or no fixed NCHW
//! size.

use std::io;
use std::process::ExitCode;

use thornbots_host::{onnx::input_size, say};

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    let (Some(model), None) = (args.next(), args.next()) else {
        say(io::stderr(), "usage: model-size MODEL.onnx");
        return ExitCode::from(2);
    };
    match std::fs::read(model).ok().as_deref().and_then(input_size) {
        Some((width, height)) => {
            say(io::stdout(), format!("{width}x{height}"));
            ExitCode::SUCCESS
        }
        None => ExitCode::FAILURE,
    }
}
