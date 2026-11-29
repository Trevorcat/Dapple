#pragma once
// Internal diagnostics only; no CAPI or retained-source behavior is introduced here.
#include <cstdint>
namespace dapple {
struct PanoCacheStats { std::uint64_t evictions=0, reloads=0, featureProxyHits=0, seamProxyHits=0; };
PanoCacheStats panoCacheStats();
}

