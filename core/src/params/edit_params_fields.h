#pragma once
// Internal: the table of numeric EditParams fields shared by clamp(), operator+=, toJson, fromJson
// and the schema. Keys are the contract keys of docs/design/requirements.md 6.3.

#include <cstddef>
#include <string>
#include <type_traits>
#include <vector>

#include "dapple/edit_params.h"

namespace dapple {

// The byte-offset registry below addresses float members through an object-relative offset, not
// offsetof. Only the slot alignment/size assumptions are asserted; EditParams keeps its strings
// and vectors and is deliberately not required to be standard-layout.
static_assert(alignof(EditParams) >= alignof(float), "EditParams must hold aligned float slots");
static_assert(sizeof(EditParams) % alignof(float) == 0, "EditParams size must be a whole number of float slots");

struct ParamField {
  std::string key;
  std::size_t offset;   // byte offset of the float inside EditParams
  float def, lo, hi;    // in internal units
  float scale;          // JSON value = internal * scale (exposure: EV * 20)
  const char* group;
  bool additive;        // operator+= adds (value - default); otherwise a non-default delta replaces
  float& ref(EditParams& p) const { return *reinterpret_cast<float*>(reinterpret_cast<char*>(&p) + offset); }
  const float& ref(const EditParams& p) const {
    return *reinterpret_cast<const float*>(reinterpret_cast<const char*>(&p) + offset);
  }
};

const std::vector<ParamField>& paramFields();

}  // namespace dapple
