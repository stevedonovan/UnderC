# Building UnderC with Lake

Run these commands from the repository root:

```sh
lake -j 4
build-lake/static/bin/ucc --help
lake -j 4 test
lake INSTALL_PREFIX=/tmp/underc install
/tmp/underc/bin/ucc examples/uccalc.cpp '2 * (3 + 4)'
```

This is a direct build using Lake 1.4; CMake is not invoked. The build and
regression setup are contained in the root `lakefile.lua`.
The Lake build currently supports Linux with GCC or Clang. It needs Lua and LuaFileSystem
(Lake's dependencies), a C/C++ compiler, `ar`, `nm`, and development packages
for libffi, readline, and ncurses. Automatic dependency discovery uses
`pkg-config`. Tests additionally use GNU `timeout`.

The library and CLI use C++11, and venv uses GNU C11 and C++14. The older
C++98 requirement in the main README does not describe the current native
sources. Release builds compile the interpreter with `-O1`.

The default target builds `libunderc.a`, `ucc`, `venv`, and `underc-embed`,
along with compiled help, version information, and the UCRI self-import
manifest. The build directory contains a complete runtime prefix: `bin/`,
`lib/uclr/`, and `include/underc/`. Its CLI can find its resources without
installation. Native test programs receive this prefix through `UC_HOME`.

## Targets

| Command | Purpose |
| --- | --- |
| `lake` or `lake all` | Library, consumers, and runtime resources |
| `lake underc` | Interpreter library only |
| `lake selfimp` | Generate the build prefix's `lib/uclr/self.imp` |
| `lake test` | Build and run the native and interpreted regressions |
| `lake INSTALL_PREFIX=/path install` | Install library, programs, public headers, and runtime resources |
| `lake clean` | Lake's standard cleanup of build targets |

Tests run every time `lake test` is requested. Their output is displayed on
failure; the final test's captured output remains in `test-output.txt` in the
build directory. The CMake-specific libffi configuration test is excluded.
The shared interpreter currently compiles out the interactive `#help` command
in `src/main.cpp`; its bootstrap test checks resource loading, while the static
build also checks `#help`. Both variants check command-line `--help`.

On this checkout, the libffi-enabled static and shared builds pass 52 of 53
regressions. `self-import.cpp` reports `native call has 1 VM argument slots;
signature requires 0`; the existing CMake-built runner produces the same
failure. `lake test` reports it as a failure, even though the interpreter
returns exit status zero. With libffi and readline disabled, all 49 applicable
regressions pass. This build conversion leaves the interpreter behavior intact.

## Configuration

Settings are Lake command-line assignments, without CMake's `-D` prefix.
Boolean settings accept `ON`/`OFF`, `true`/`false`, or `1`/`0`.

```sh
lake UCL_SHARED=ON -j 4
lake UCL_SHARED=ON test
lake UCL_SHARED=ON INSTALL_PREFIX=/tmp/underc-shared install
lake -g -j 4
lake UCL_USE_READLINE=OFF -j 4
lake BUILD_DIR=build-lake/native UCL_LIBFFI=OFF -j 4 test
lake CC=clang CXX=clang++ BUILD_DIR=build-lake/clang -j 4
```

| Setting | Default |
| --- | --- |
| `BUILD_DIR` | `build-lake/static` or `build-lake/shared`, with `-debug` for debug builds |
| `INSTALL_PREFIX` | `/usr/local` |
| `DESTDIR` | Empty; prepended to the install prefix for staging |
| `UCL_SHARED` | `OFF` |
| `UCL_USE_READLINE` | `ON` |
| `UCL_LIBFFI` | `ON` |
| `UCL_LEGACY_CPP_IMPORTS` | `ON` |
| `UCL_DISABLE_NATIVE_ABI` | `OFF` |
| `UCL_STRICT_CONVERSIONS` | `OFF` |
| `UCL_SANITIZERS` | `OFF` |
| `UNDERC_VM_BITS` | Compiler's pointer width |
| `UCL_COMPILE_ONLY_NARROW_VM` | `OFF` |

Repeat configuration assignments for later commands, or place them in a
local `lakeconfig.lua`. Lake does not retain command-line assignments between
invocations. A configuration dependency causes recompilation when the build's
options change. Separate directories are recommended when comparing variants.

To use a libffi without pkg-config metadata, supply both paths:

```sh
lake LIBFFI_INCLUDE_DIR=/opt/libffi/include \
     LIBFFI_LIBRARY=/opt/libffi/lib/libffi.a
```

The compiler checks the VM width; a word narrower than a pointer is rejected
unless the compile-only switch is enabled. Such a build cannot run tests.
Disabling libffi on a 64-bit host requires Linux System V x86-64.

The parser in `src/gen` is used verbatim when both generated files exist.
If either is missing, GNU Bison regenerates the pair from `src/build/parser.y`.
The self-import manifest is generated with `nm` and Lua, with the same symbol
selection as `src/build/xnames.awk`; no addresses are embedded.

The existing CMake build remains available, including its Windows support and
installed CMake package metadata. Lake installations provide the library and
headers directly and do not generate a CMake package. For example, a native
consumer of the default static installation can be compiled with:

```sh
g++ -std=c++11 -I/tmp/underc/include embed/main.cpp \
    -L/tmp/underc/lib -lunderc -lffi -lreadline -lncurses -ldl -lm \
    -Wl,--export-dynamic -o /tmp/underc-example
UC_HOME=/tmp/underc /tmp/underc-example
```
