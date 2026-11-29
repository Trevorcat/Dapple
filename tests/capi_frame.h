#pragma once
#include "dapple/dapple_c.h"

// Tests exercise the public frame entry; no legacy rendering API is retained.
inline int32_t dappleTestFrame(DappleSession* session,const char* params,const char* lut,int32_t edge,DappleImage* output) {
  DappleFrameRequest request{};
  request.size=sizeof request;request.long_edge=edge;request.flags=DAPPLE_FRAME_EXACT;request.flags=DAPPLE_FRAME_EXACT;
  return dapple_session_render_frame(session,params,lut,&request,output,nullptr);
}
