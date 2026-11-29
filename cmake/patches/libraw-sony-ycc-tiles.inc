  // dapple patch 3: independent Sony YCC tiles, bounded private working sets.
  const size_t dapple_worker_bytes = size_t(maxcomprlen) + 4u + size_t(tilesize) * sizeof(uint16_t);
  const size_t dapple_budget = size_t(std::min<INT64>(64LL * 1024LL * 1024LL,
      INT64(imgdata.rawparams.max_raw_memory_mb) * 1024LL * 1024LL / 8LL));
  int dapple_workers = 1;
#ifdef LIBRAW_USE_OPENMP
  const char *dapple_serial = std::getenv("DAPPLE_LIBRAW_YCC_SERIAL");
  if (!dapple_serial || std::strcmp(dapple_serial, "1") != 0)
    dapple_workers = std::min(std::min(tiles, omp_get_max_threads()),
        std::min(8, int(std::max<size_t>(1, dapple_budget / dapple_worker_bytes))));
#endif
  std::mutex dapple_io_mutex;
  std::atomic<bool> dapple_failed{false};
  std::exception_ptr dapple_error;
#ifdef LIBRAW_USE_OPENMP
#pragma omp parallel num_threads(dapple_workers) if(dapple_workers > 1)
#endif
  {
    std::vector<uint8_t> iobuffer;
    std::vector<uint16_t> tilebuffer;
#ifdef LIBRAW_USE_OPENMP
#pragma omp for schedule(dynamic, 1)
#endif
    for (int tile = 0; tile < tiles; tile++)
    {
      if (dapple_failed.load(std::memory_order_relaxed)) continue;
      try
      {
        if (iobuffer.empty()) iobuffer.resize(size_t(maxcomprlen) + 4u);
        if (tilebuffer.empty()) tilebuffer.resize(size_t(tilesize));
        int readed;
        {
          // Only the input cursor is shared. Decompression and conversion never
          // hold this lock; their output rectangles are disjoint and clipped.
          std::lock_guard<std::mutex> lock(dapple_io_mutex);
          if (dapple_failed.load(std::memory_order_relaxed)) continue;
          checkCancel();
          ifp->seek(toffsets[tile], SEEK_SET);
          readed = ifp->read(iobuffer.data(), 1, tlengths[tile]);
          if (unsigned(readed) != tlengths[tile]) throw LIBRAW_EXCEPTION_IO_EOF;
        }
        LibRaw_SonyYCC_Decompressor dec(iobuffer.data(), readed);
        if (dec.sof.cps != 3 || dec.state != LibRaw_LjpegDecompressor::State::OK)
          throw LIBRAW_EXCEPTION_IO_CORRUPT;
        if (!dec.decode_sony(tilebuffer, UD.tile_width * 3, UD.tile_length))
          throw LIBRAW_EXCEPTION_IO_CORRUPT;
        const int tilerow = tile / tile_w, tilecol = tile % tile_w;
        if (imgdata.rawparams.specials & LIBRAW_RAWSPECIAL_SRAW_NO_RGB)
        {
          if (imgdata.rawparams.specials & LIBRAW_RAWSPECIAL_SRAW_NO_INTERPOLATE)
            copy_ycc(imgdata.image, S.raw_width, S.raw_height, tilerow * UD.tile_length, tilecol * UD.tile_width,
                tilebuffer.data(), UD.tile_width, UD.tile_length, dec.sof.components[0].subsample_h, dec.sof.components[0].subsample_v);
          else
            copy_ycc(imgdata.image, S.raw_width, S.raw_height, tilerow * UD.tile_length, tilecol * UD.tile_width,
                tilebuffer.data(), UD.tile_width, UD.tile_length, 1, 1);
        }
        else
          ycc2rgb(imgdata.image, S.raw_width, S.raw_height, tilerow * UD.tile_length, tilecol * UD.tile_width,
              tilebuffer.data(), UD.tile_width, UD.tile_length);
      }
      catch (...)
      {
        // No exception may cross an OpenMP region. Join all workers, then let
        // LibRaw's original caller translate the original exception/status.
        std::lock_guard<std::mutex> lock(dapple_io_mutex);
        if (!dapple_error) dapple_error = std::current_exception();
        dapple_failed.store(true, std::memory_order_relaxed);
      }
    }
  }
  if (dapple_error) std::rethrow_exception(dapple_error);
