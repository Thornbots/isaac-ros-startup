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

//! Just enough protobuf to find an ONNX model's input size.

enum Value<'a> {
    Number(u64),
    Bytes(&'a [u8]),
}

fn varint(input: &mut &[u8]) -> Option<u64> {
    let mut value = 0;
    for shift in (0..64).step_by(7) {
        let (&byte, rest) = input.split_first()?;
        *input = rest;
        value |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return Some(value);
        }
    }
    None
}

/// Every `want` field of a message, or nothing if the message is malformed.
fn fields(mut input: &[u8], want: u64) -> Option<Vec<Value<'_>>> {
    let mut found = Vec::new();
    while !input.is_empty() {
        let key = varint(&mut input)?;
        let size = match key & 7 {
            0 => {
                let number = varint(&mut input)?;
                if key >> 3 == want {
                    found.push(Value::Number(number));
                }
                continue;
            }
            1 => 8,
            2 => usize::try_from(varint(&mut input)?).ok()?,
            5 => 4,
            _ => return None,
        };
        if size > input.len() {
            return None;
        }
        let (bytes, rest) = input.split_at(size);
        input = rest;
        if key >> 3 == want {
            found.push(Value::Bytes(bytes));
        }
    }
    Some(found)
}

fn child(input: &[u8], want: u64) -> Option<&[u8]> {
    match fields(input, want)?.first()? {
        Value::Bytes(bytes) => Some(bytes),
        Value::Number(_) => None,
    }
}

/// Width and height of the first input, if it is NCHW with a fixed size.
pub fn input_size(model: &[u8]) -> Option<(u64, u64)> {
    // ModelProto.graph, GraphProto.input, ValueInfoProto.type, TypeProto.tensor_type, Tensor.shape
    let shape = [7, 11, 2, 1, 2].into_iter().try_fold(model, child)?;
    let dims = fields(shape, 1)?;
    let [_, _, height, width] = &dims[..] else {
        return None;
    };
    let fixed = |dim: &Value| {
        let Value::Bytes(dim) = dim else { return None };
        match fields(dim, 1)?.first()? {
            // Absent for a dynamic size.
            Value::Number(size) if *size > 0 => Some(*size),
            _ => None,
        }
    };
    Some((fixed(width)?, fixed(height)?))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn field(number: u8, data: &[u8]) -> Vec<u8> {
        [&[number << 3 | 2, data.len() as u8], data].concat()
    }

    fn model(dims: &[Option<u16>]) -> Vec<u8> {
        let dim = |size: &Option<u16>| match size {
            Some(size) => field(1, &[8, (size & 0x7f) as u8 | 0x80, (size >> 7) as u8]),
            None => field(1, &field(2, b"batch")),
        };
        let shape: Vec<u8> = dims.iter().flat_map(dim).collect();
        let tensor = [vec![8, 1], field(2, &shape)].concat();
        let input = [field(1, b"images"), field(2, &field(1, &tensor))].concat();
        [vec![8, 8], field(7, &field(11, &input))].concat()
    }

    #[test]
    fn reads_width_and_height_of_an_nchw_input() {
        let size = |dims: &[Option<u16>]| input_size(&model(dims));
        assert_eq!(
            size(&[Some(1), Some(3), Some(544), Some(960)]),
            Some((960, 544))
        );
        assert_eq!(
            size(&[None, Some(3), Some(640), Some(640)]),
            Some((640, 640))
        );
        assert_eq!(size(&[Some(1), Some(3), None, Some(960)]), None);
        assert_eq!(size(&[Some(1), Some(3), Some(0), Some(960)]), None);
        assert_eq!(size(&[Some(544), Some(960)]), None);
    }

    #[test]
    fn damaged_files_have_no_size() {
        let whole = model(&[Some(1), Some(3), Some(544), Some(960)]);
        for end in 0..whole.len() {
            assert_eq!(input_size(&whole[..end]), None, "{end}");
        }
        assert_eq!(input_size(b"onnx"), None);
        assert_eq!(input_size(&[0xff; 32]), None);
    }
}
