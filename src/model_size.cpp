// Copyright 2026 Thornbots
// SPDX-License-Identifier: GPL-3.0-or-later
// Prints an ONNX model's input size as WIDTHxHEIGHT. Exit 1: not an ONNX file, or no fixed NCHW size.
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <iterator>
#include <string>
#include <string_view>
#include <vector>

namespace {
bool varint(std::string_view &in, std::uint64_t &value) {
  value = 0;
  for (int shift = 0; shift < 64 && !in.empty(); shift += 7) {
    const auto byte = static_cast<unsigned char>(in.front());
    in.remove_prefix(1);
    value |= static_cast<std::uint64_t>(byte & 0x7f) << shift;
    if (!(byte & 0x80)) return true;
  }
  return false;
}

struct Field {
  std::string_view bytes;
  std::uint64_t value = 0;
};

std::vector<Field> fields(std::string_view in, std::uint64_t want) {
  std::vector<Field> found;
  while (!in.empty()) {
    std::uint64_t key = 0;
    Field field;
    if (!varint(in, key)) return {};
    std::uint64_t size = 0;
    switch (key & 7) {
      case 0: if (!varint(in, field.value)) return {}; break;
      case 1: size = 8; break;
      case 2: if (!varint(in, size)) return {}; break;
      case 5: size = 4; break;
      default: return {};
    }
    if (size > in.size()) return {};
    field.bytes = in.substr(0, size);
    in.remove_prefix(size);
    if (key >> 3 == want) found.push_back(field);
  }
  return found;
}

std::string_view child(std::string_view in, std::uint64_t want) {
  const auto found = fields(in, want);
  return found.empty() ? std::string_view{} : found.front().bytes;
}
}  // namespace

int main(int argc, char **argv) {
  if (argc != 2) {
    std::fputs("usage: model-size MODEL.onnx\n", stderr);
    return 2;
  }
  std::ifstream file(argv[1], std::ios::binary);
  const std::string model{std::istreambuf_iterator<char>(file), {}};
  // ModelProto.graph, GraphProto.input, ValueInfoProto.type, TypeProto.tensor_type, Tensor.shape
  const auto input = child(child(model, 7), 11);
  const auto dims = fields(child(child(child(input, 2), 1), 2), 1);
  if (dims.size() != 4) return 1;
  std::uint64_t size[4]{};
  for (int i = 2; i < 4; ++i) {
    const auto value = fields(dims[i].bytes, 1);  // absent for a dynamic size
    if (value.empty() || value.front().value == 0) return 1;
    size[i] = value.front().value;
  }
  std::printf("%sx%s\n", std::to_string(size[3]).c_str(), std::to_string(size[2]).c_str());
  return 0;
}
