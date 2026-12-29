// The bindgen parse shim (lutaml/lutaml#2028): shadow clang's <intrin.h>
// for the header parse only. On Ruby 4.1 mswin the Windows headers pull in
// clang 20+'s intrinsics headers, whose AVX-512 elementwise-fshr/fshl
// builtins the libclang doing the parse lacks ("invalid conversion
// between vector type '__m512i' ... and integer type 'int'"). The parse
// needs none of the intrinsics — their use in inline bodies would be an
// implicit declaration (a warning under -fms-extensions).
#pragma once
