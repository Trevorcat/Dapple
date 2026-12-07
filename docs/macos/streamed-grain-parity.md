# A rare Portra 400 grain difference on Apple M1

The 8-bit red channel of the phase 1 RAW export differed by 93 at pixel (974, 5293), measured from the top left. Streamed Metal produced RGB (29, 29, 29). Streamed CPU produced (122, 36, 63). The file was the 9568 × 6376 Sony ILCE-7RM4 sample DSC00396.ARW, with the app's automatic correction and Portra 400 at 100%.

## The particle count at that pixel

A diagnostic CPU build recorded the inputs and output of `poisson8` inside `grainRow`. On Metal, a diagnostic blit read the developed density and the first grain layer immediately after the actual grain dispatch. It also saved the dispatch uniform and grain lookup table. Both backends used CPU demosaicing in this experiment.

The packed GPU origin and the absolute pixel gave the same PCG word as the CPU, **4294958681**, in the red channel's first layer. The uniform random variate was **0.9999979734**. The Metal input was an RGBA16F texture. Its density was slightly lower than the CPU float value.

| Red layer 0 | CPU | Metal |
| --- | ---: | ---: |
| Developed density | 0.0211507082 | 0.0211334229 |
| Expected particle count λ | 0.3227737248 | 0.3225859404 |
| Initial probability from the shared exponential polynomial | 0.7241361737 | 0.7242721915 |
| Cumulative probability at loop exit | 0.9999979138 | 0.9999979734 |
| Sampled particle count | 23 | 7 |

For λ below 4, both implementations invert the Poisson cumulative distribution. They start with an approximation to exp(−λ), add successive probabilities, and stop when the sum reaches the random draw or 23 iterations have run. At the CPU density the approximate sum saturates one float ULP below this particular draw. The CPU therefore counts all 23 iterations. At the Metal density the rounded sum reaches the draw at 7. The measured GPU layer output was 0.64453125, corresponding to 7 particles after undoing the layer scale and half rounding.

A single-thread replay on the M1 GPU returned 23 for the CPU λ and 7 for the Metal λ. Replaying the CPU input with an accurately rounded exp(−λ) gave 5. The large discrepancy comes from the shared approximate sampler's sensitivity in its extreme upper tail. The half-precision density change exposes it. With film grain disabled, the same pixel was (27, 27, 27) in both renders.

## Corrected sampler

For the highest 1/1024 of draws at λ below 4, both implementations invert the upper tail from the original 24-bit half-bin. Summing unnormalized masses down from 24 avoids the nearly saturated cumulative sum. Both traced inputs now produce 5 particles. In a streamed full-resolution comparison the pixel was RGB (28, 28, 28) on both backends. Mean absolute channel difference across the image was 0.83448, p99 was 5 and the maximum was 20. Before and after CPU golden dumps on arm64 were identical across 153 frames and 19,654,162 pixels. [CPU spatial kernel](../../core/src/film_spatial_kernels.inc), [shared GPU grain shader](../../core/engine/shaders/film_grain.comp)
