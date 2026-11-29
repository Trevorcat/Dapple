// Prints the real native parameter schema (dapple_params_schema_json). Built by tools/check-all.sh
// and fed to app/test/params_schema_contract_test.dart through DAPPLE_PARAMS_SCHEMA, so the UI
// wire contract is always checked against the just-built engine, never a hand-written copy.
#include <cstdio>

#include "dapple/edit_params.h"

int main() {
  const std::string json = dapple::paramsSchemaJson();
  std::fputs(json.c_str(), stdout);
  std::fputc('\n', stdout);
  return 0;
}
