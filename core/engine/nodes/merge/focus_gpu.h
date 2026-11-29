#pragma once
namespace dapple::engine::gpu::merge {
// Registration only; no Context/device is created until an eligible merge asks.
void installFocusBackend();
}
