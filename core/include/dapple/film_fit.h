#pragma once
// The scene range fit fused into the film's log-exposure stage (docs/engine/pipeline-architecture.md, section 18).
//
// A scalar gain g commutes with the film's input matrix (log10(M (g x)) = log10 g + log10(M x)), so the fit's gain is an additive offset of the film's
// log10 exposure x_c of every channel; its chroma step is a scale about the neutral axis in the same space:
//   d_c = x_c - o_c (o_c: log10 exposure of a neutral), m = sum_c w_c d_c (w: the luminance weights of the neutral axis in film space, sum 1),
//   x_c' = x_c + ds (d_c - m) + dl                                    dl = log10 g, ds = chroma scale - 1.
// A pixel with dl == 0 and ds == 0 comes out bit-exact. The per-pixel (dl, ds) are produced by a FitHook from the film's input pixel (pre-gain
// linear ProPhoto) and its position: hdr::fitTermsRow (core/src/hdr_field.cpp), the gain table and the chroma factor of the HDR fit.
#include <cstddef>

namespace dapple::film {

struct FitHook {
  const void* ctx = nullptr;
  // n pixels of film input rgb (interleaved, pre-gain) whose first pixel has the frame index p0 = y * width + x: dl[i] = log10 g, ds[i] = chroma scale - 1.
  void (*terms)(const void* ctx, std::size_t p0, const float* rgb, int n, float* dl, float* ds) = nullptr;
  explicit operator bool() const { return terms != nullptr; }
};

}  // namespace dapple::film
