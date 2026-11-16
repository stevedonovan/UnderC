-- UnderC's direct Lake build. Run `lake`, `lake test`, or `lake install`.
-- Configuration is supplied as NAME=value (see BUILD-LAKE.md).

-- Helpers for options, commands, and generated resources.

local function option(name, fallback)
    local value = _G[name]
    if value == nil then return fallback end
    value = tostring(value):lower()
    assert(value == 'on' or value == 'off' or value == '1' or value == '0' or value == 'true' or value == 'false', name..' must be ON or OFF')
    return value == 'on' or value == '1' or value == 'true'
end

local function quote(s)
    return "'"..s:gsub("'", "'\\''").."'"
end

local function exec(command, allow_failure)
    print(command)
    local ok, code = utils.execute(command)
    code = code or (ok and 0 or 1)
    assert(ok or allow_failure, 'Command failed ('..code..'): '..command)
    return code
end

local function capture(command)
    -- Unlike utils.shell, check the command's exit status as well as its output.
    local pipe = assert(io.popen(command, 'r'))
    local output = pipe:read('*a')
    local ok = pipe:close()
    assert(ok, 'Command failed: '..command)
    return output
end

local function write_changed(destination, content)
    if file.read(destination) ~= content then assert(file.write(destination, content)) end
end

local function files(directory)
    local result = path.files_from_mask(directory..'/*', true)
    table.sort(result)
    return result
end

local function copy_target(source, destination)
    return target(destination, {source}, function() assert(file.copy(source, destination)) end)
end

local function help_header(t)
    local function block(source)
        local text = assert(file.read(source)):gsub('\r', '')
        local value = assert(text:match('GENERATE_HELP_H_CONTENT_CLI_START[^\n]*\n(.-)\n[^\n]*GENERATE_HELP_H_CONTENT_CLI_END'), 'Missing help markers in '..source)
        value = value:gsub('```text\n', ''):gsub('\n```', ''):gsub('```', '')
        return '"'..value:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n"\n"')..'"'
    end
    assert(file.write(t.target, '/* Generated from README.md and cli/README.md. */\n#ifndef UNDERC_HELP_H\n#define UNDERC_HELP_H\n'..
        'static const char UC_HELP_INTERACTIVE[] =\n'..block('README.md')..';\n'..
        'static const char UC_HELP_COMMANDLINE[] =\n'..block('cli/README.md')..';\n#endif\n'))
end

local function manifest(library, destination)
    -- Separate capture from filtering so an nm failure cannot hide in a pipeline.
    local symbols = capture((NM or 'nm')..' -g --defined-only '..quote(library))
    local seen, result = {}, {'UC3 AUTO'}
    local names = [[XTrace XEntry XFunction XType XNTable XClass XModule XTemplateFun
        uc_global uc_std uc_eval_method uc_ucri_init ucri_instruction_counter]]

    for line in symbols:gmatch('[^\n]+') do
        local name = line:match('(%S+)%s*$')
        if name and not line:find('_Rb_tree', 1, true) then
            for match in list(names) do
                if line:find(match, 1, true) and not seen[name] then
                    seen[name] = true
                    table.insert(result, name)
                end
            end
        end
    end
    path.mkdir(path.dirname(destination))
    assert(file.write(destination, table.concat(result, '\n')..'\n'))
end

-- Build configuration and compiler ABI.

if WINDOWS or PLAT ~= 'Linux' then
    quit 'This Lake build currently supports Linux with GCC or Clang.'
end

local shared = option('UCL_SHARED', false)
local readline = option('UCL_USE_READLINE', true)
local ffi = option('UCL_LIBFFI', true)
local debug = option('DEBUG', false)
lake.set_flags{DEBUG=debug}

local out = BUILD_DIR or ('build-lake/'..(shared and 'shared' or 'static')..(debug and '-debug' or ''))
local prefix = INSTALL_PREFIX or '/usr/local'
local inc = out..'/include'
local generated = out..'/generated'
path.mkdir(generated)
path.mkdir(inc..'/underc')

local macros = capture((CXX or 'g++')..' -dM -E -x c++ /dev/null')
local host_bits = assert(tonumber(macros:match('#define __SIZEOF_POINTER__ (%d+)'))) * 8
local bits = tonumber(UNDERC_VM_BITS or host_bits)
assert(bits == 16 or bits == 32 or bits == 64, 'UNDERC_VM_BITS must be 16, 32, or 64')

local narrow = option('UCL_COMPILE_ONLY_NARROW_VM', false)
assert(bits >= host_bits or narrow, 'VM word cannot be narrower than host pointers; use UCL_COMPILE_ONLY_NARROW_VM=ON for compile checks')
local sysv = macros:find('#define __x86_64__ 1', 1, true) ~= nil
assert(ffi or host_bits == 32 or sysv, 'UCL_LIBFFI=OFF requires a built-in native dispatcher')

-- Feature definitions and external libraries.

local defines = {'_CONSOLE', '_FAKE_IOSTREAM', '_MSTRING', 'UNDERC_VM_BITS='..bits}
local needs = {'dl', 'math'}
local libflags = ''
local includes = {'include', 'include/underc', inc, inc..'/underc', generated, 'src/gen'}

local function define(name, enabled)
    if enabled then table.insert(defines, name..'=1') end
end

define('UCL_SHARED', shared)
define('UCL_SYSV_X86_64', sysv)
define('UCL_LIBFFI', ffi)
define('_USE_READLINE', readline)
define('UCL_DISABLE_NATIVE_ABI', option('UCL_DISABLE_NATIVE_ABI', false))
define('UCL_LEGACY_CPP_IMPORTS', option('UCL_LEGACY_CPP_IMPORTS', true))
define('UCL_COMPILE_ONLY_NARROW_VM', narrow)

if readline then list.extend(needs, {'readline', 'ncurses'}) end

assert((LIBFFI_INCLUDE_DIR ~= nil) == (LIBFFI_LIBRARY ~= nil),
    'LIBFFI_INCLUDE_DIR and LIBFFI_LIBRARY must be supplied together')
if ffi then
    if LIBFFI_LIBRARY then
        table.insert(includes, LIBFFI_INCLUDE_DIR)
        libflags = quote(LIBFFI_LIBRARY)
    else
        table.insert(needs, 'libffi')
    end
end

local sanitizer = option('UCL_SANITIZERS', false) and ' -fsanitize=address,undefined -fno-omit-frame-pointer' or ''
local flags = '-std=c++11'..sanitizer..(shared and ' -fPIC' or '')
if option('UCL_STRICT_CONVERSIONS', false) then flags = flags..' -Wconversion -Wsign-conversion' end

-- Lake tracks headers, but not changes to compiler options. A content-based
-- configuration dependency makes switching options in one directory safe.
local config = generated..'/config'
write_changed(config, table.concat({table.concat(defines, ' '), table.concat(includes, ' '),
    table.concat(needs, ' '), flags, libflags, tostring(CXX), tostring(CC), tostring(debug)}, '\n'))

-- Generated version, help text, and parser.

local version = target(inc..'/underc/version.h', {'src/version.h.in', 'lakefile.lua'}, function(t)
    assert(file.write(t.target, (assert(file.read('src/version.h.in')):gsub('@PROJECT_VERSION@', '1.5.4'))))
end)

local help = target(generated..'/help.h', {'README.md', 'cli/README.md', 'lakefile.lua'}, help_header)

local parser
-- Match the source distribution's policy: use the cached parser verbatim.
if not path.exists('src/gen/tparser.cpp') or not path.exists('src/gen/tparser.h') then
    parser = target('src/gen/tparser.cpp', {'src/build/parser.y', action(function() end)}, function()
        path.mkdir 'src/gen'
        exec 'bison -y -Wno-conflicts-sr -Wno-conflicts-rr -Wno-other --defines=src/gen/tparser.h -o src/gen/tparser.cpp src/build/parser.y'
    end)
    target('src/gen/tparser.h', {parser})
end

-- Interpreter library and native-call assembly.

local sources = [[
    src/breakpoints src/bytecode_optimizer src/class src/code src/common src/directcall src/dissem
    src/engine src/errors src/ex_vfscanf src/expressions src/function src/function_match
    src/hard_except src/imports src/iostrm src/keywords src/lexer src/main src/mangle src/mstring
    src/operators src/os src/program src/subst src/table src/templates src/tokens src/types
    src/uc_tokens src/ucri src/utils src/dll_entry src/gen/tparser
]]

local compile_deps = {version, help, config}
if parser then table.insert(compile_deps, parser) end

local objects = cpp.group{src=sources, odir=out..'/obj/engine', incdir=includes, defines=defines,
    flags=flags, needs=needs, debug=debug, optimize='O1', strict=false,
    compile_deps=compile_deps}

local inputs = {objects}
if sysv then
    table.insert(inputs, c.group{src='src/sysv_abi_x86_64', ext='.S', odir=out..'/obj/asm', flags=shared and '-fPIC' or ''})
end

local library = (shared and cpp.shared or cpp.library){out..'/lib/'..(shared and 'libunderc' or 'underc'),
    inputs=inputs, needs=needs,
    libflags=libflags..sanitizer..(shared and ' -Wl,-soname,libunderc.so' or ''), strip=false}
target('underc', {library})

-- Address-free UCRI self-import manifest.

local selfimp = target(out..'/lib/uclr/self.imp', {library, 'src/build/xnames.awk', 'lakefile.lua'}, function(t)
    manifest(library.target, t.target)
end)
target('selfimp', {selfimp})

-- Construct a runnable prefix in the build directory, so bin/ucc finds its
-- resources without setting UC_HOME or first installing the interpreter.

local runtime = {version, selfimp}
for _, source in ipairs(files('include/underc/uclstl')) do
    table.insert(runtime, copy_target(source, out..'/'..source))
end
table.insert(runtime, copy_target('src/uclr/defs.h', out..'/lib/uclr/defs.h'))

local public_headers = 'export fblock listx mstring ucdl ucembed ucri vm_types xtrace'
for name in list(public_headers) do
    table.insert(runtime, copy_target('include/underc/'..name..'.h', inc..'/underc/'..name..'.h'))
end

-- Command-line programs and embedding example.

local function program(name, source, extra)
    extra = extra or {}
    return cpp.program{out..'/bin/'..name, src=source, deps=extra.standalone and {} or {library},
        incdir={'include', 'include/underc', inc}, odir=out..'/obj/'..name,
        compile_deps={version, config}, flags=(extra.flags or '-std=c++11')..sanitizer,
        defines=extra.defines, inputs=extra.inputs, needs=needs,
        libflags=libflags..sanitizer..(shared and " -Wl,-rpath,'$ORIGIN/../lib'" or ''),
        export=true, strip=false, strict=false, debug=debug}
end

local cli = program('ucc', 'cli/main', {defines=shared and 'UCC_SHARED=1' or nil})
local embed = program('underc-embed', 'embed/main')

-- venv combines a C11 launcher with a C++14 interpreter bridge.

local venv_c = c.group{src='venv/src/*', odir=out..'/obj/venv-c', incdir='venv/src',
    flags='-std=gnu11'..sanitizer, defines='PLATFORM_LINUX', compile_deps=config, strict=false, debug=debug}
local venv_cpp = cpp.group{src='venv/src/underc_bridge', odir=out..'/obj/venv-cpp',
    incdir={'include', inc, 'venv/src'}, flags='-std=c++14'..sanitizer,
    defines='PLATFORM_LINUX', compile_deps={version, config}, strict=false, debug=debug}
local venv = program('venv', nil, {inputs={venv_c, venv_cpp}})
local all = target('all', {library, cli, embed, venv, runtime})

-- Native and interpreted regression tests.

do
    local runner = program('underc-regression-runner', 'regressiontests/runner')
    local deps, cases = {runtime, runner}, {}

    -- These native tests locate their interpreted fixtures beneath UC_HOME.
    for _, name in ipairs({'callback-method-source.cpp', 'native-shell-env.cvc'}) do
        table.insert(deps, copy_target('regressiontests/'..name, out..'/regressiontests/'..name))
    end

    local function add(name, executable, args, expected, fails, input)
        table.insert(cases, {name=name, executable=executable.target, args=args or {},
            expected=expected, fails=fails, input=input})
    end

    -- Native API regressions.

    for _, spec in ipairs({
        {'embed-binding'}, {'uc-load', nil, 'Hello from underc'},
        {'home-dir-api', {path.abs(out)}, 'home-dir-api-ok'},
        {'native-pocket-string', nil, 'native-pocket-string-ok'},
        {'basename-handling', nil, 'basename-handling-ok'},
        {'public-headers', nil, 'public-header-layout=1.5.4'},
        {'host-abi-width'}, {'abi-layout-host'}, {'ucri-bytecode'},
    }) do
        local standalone = spec[1] == 'native-pocket-string' or spec[1] == 'host-abi-width'
        local executable = program('test-'..spec[1], 'regressiontests/'..spec[1], {standalone=standalone})
        table.insert(deps, executable)
        add(spec[1], executable, spec[2], spec[3])
    end

    if ffi or sysv then
        local executable = program('test-libffi-callback', 'regressiontests/libffi-callback')
        table.insert(deps, executable)
        add('libffi-callback', executable)
    end

    if ffi then
        for _, name in ipairs({'native-constant-arguments', 'native-shell-env', 'libffi-aggregate'}) do
            local executable = program('test-'..name, 'regressiontests/'..name)
            table.insert(deps, executable)
            add(name, executable, nil, name ~= 'libffi-aggregate' and name..'-ok' or nil)
        end
        add('example-uccalc', runner, {'examples/uccalc.cpp', '2 * (3 + 4)'}, '14')
    end

    -- Interpreted source regressions and their expected output.

    local sources = {
        'pointer.c', 'printf.c', 'bundled-c-library.cpp', 'bundled-c-library-imports.cpp',
        'exception-handling.cpp', 'object-value-semantics.cpp', 'runtime-new-in-method.cpp',
        'reference-return.cpp', 'deep-pointer.cpp', 'bitwise-or.c', 'bitwise-precedence.cpp',
        'switch-in-function.cpp', 'member-template.cpp', 'iso-c-keywords.c', 'iso-cpp-keywords.cpp',
        'process-linux.c', 'enum-redeclaration.cpp', 'uc_vector_construct.cpp', 'uclstl-search.cpp',
        'vector-operations.cpp', 'map-operations.cpp', 'local-slot-allocation.cpp',
        'new-array-construction.cpp', 'vector-of-string.cpp', 'map-copy-semantics.cpp',
        'map-of-vector-string.cpp', 'array-allocation-churn.cpp', 'abi-layout.cpp', 'self-import.cpp',
    }
    if ffi or sysv then table.insert(sources, 'native-eight-arguments.cpp') end

    local expected_output = {
        ['bundled-c-library.cpp']='gcvt=12.5 bundled-c-library-ok atexit-ok',
        ['bundled-c-library-imports.cpp']='bundled-c-library-imports-ok',
        ['exception-handling.cpp']='exception-handling-ok',
        ['object-value-semantics.cpp']='object-value-semantics-ok',
        ['process-linux.c']='README.md', ['uclstl-search.cpp']='uclstl-search-ok',
        ['local-slot-allocation.cpp']='local-slot-allocation-ok',
        ['new-array-construction.cpp']='new-array-construction-ok',
        ['vector-of-string.cpp']='vector-of-string-ok',
        ['map-copy-semantics.cpp']='map-copy-semantics-ok',
        ['map-of-vector-string.cpp']='map-of-vector-string-ok',
        ['array-allocation-churn.cpp']='array-allocation-churn-ok',
        ['self-import.cpp']='self-import:',
    }

    for _, source in ipairs(sources) do
        add(source, runner, {'regressiontests/'..source}, expected_output[source])
    end

    add('argv-pointer', runner, {'regressiontests/argv-pointer.cpp', 'okay'})

    for level = 0, 3 do
        add('bytecode-optimization-O'..level, runner,
            {'-O'..level, 'regressiontests/bytecode-optimization.cpp'}, 'optimized=54')
    end

    for _, name in ipairs({'enum-redeclaration-changed.cpp', 'enum-redeclaration-missing.cpp'}) do
        add(name, runner, {'regressiontests/'..name}, nil, true)
    end

    -- Interactive resource loading and compiled-in help.

    -- src/main.cpp excludes #help when UCL_SHARED is defined.
    local bootstrap_expected = {'interactive resource bootstrap loaded'}
    if not shared then table.insert(bootstrap_expected, 'Quit session') end
    add('interactive-bootstrap', runner, {}, bootstrap_expected, false,
        'regressiontests/interactive-bootstrap.in')
    add('command-line-help', runner, {'--help'}, 'Override UC_HOME')

    -- Run every case on each invocation of `lake test`.

    target('test', deps, function()
        local failures = 0
        for _, case in ipairs(cases) do
            local log = out..'/test-output.txt'
            local command = 'UC_HOME='..quote(path.abs(out))..' timeout 120 '..quote(case.executable)
            for _, arg in ipairs(case.args) do command = command..' '..quote(arg) end
            if case.input then command = command..' < '..quote(case.input) end

            local code = exec(command..' > '..quote(log)..' 2>&1', true) or 0
            local output = assert(file.read(log))
            local ok = case.fails and code ~= 0 and code ~= 124 or not case.fails and code == 0

            local expected = case.expected
            if type(expected) == 'string' then expected = {expected} end
            for _, text in ipairs(expected or {}) do
                ok = ok and output:find(text, 1, true) ~= nil
            end

            if ok then
                print('PASS '..case.name)
            else
                failures = failures + 1
                print('FAIL '..case.name..' (exit '..code..')\n'..output)
            end
        end

        print((#cases - failures)..'/'..#cases..' regressions passed')
        assert(failures == 0, failures..' regression(s) failed')
    end)
end

-- Installation.

target('install', {all}, function()
    local dest = (DESTDIR or '')..prefix

    for _, source in ipairs(files(inc)) do
        assert(file.copy(source, dest..'/include'..source:sub(#inc + 1)))
    end

    for _, source in ipairs(files(out..'/lib')) do
        assert(file.copy(source, dest..'/lib'..source:sub(#(out..'/lib') + 1)))
    end

    for _, executable in ipairs({cli, venv, embed}) do
        local destination = dest..'/bin/'..path.basename(executable.target)
        assert(file.copy(executable.target, destination))
        exec('chmod +x '..quote(destination))
    end

    print('Installed UnderC to '..dest)
end)

default {all}
