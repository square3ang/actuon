"""Copy the transitive runtime libraries of a cross-built executable."""

import re
import shutil
import subprocess
import sys
from pathlib import Path

exe, source, dest = map(Path, sys.argv[1:])
windows = exe.suffix == ".exe"
libraries = {p.name.lower(): p for p in source.glob("*.dll")} if windows else {}
pending = [exe]
while pending:
    binary = pending.pop()
    if windows:
        output = subprocess.check_output(["objdump", "-p", binary], text=True)
        imports = re.findall(r"DLL Name: (\S+)", output)
        # Wine checks imports not provided by UCRT64 against the system DLLs.
        needed = [libraries[name.lower()] for name in imports if name.lower() in libraries]
    else:
        output = subprocess.check_output(["llvm-otool", "-L", binary], text=True)
        imports = re.findall(r"\t(\S+) \(compatibility version", output)
        # Every import below is explicit; Homebrew's build-time search paths would point outside the app.
        args = ["-delete_all_rpaths"]
        if binary != exe:
            imports.pop(0)  # LC_ID_DYLIB precedes the imports.
            args.extend(["-id", "@loader_path/" + binary.name])
        needed = []
        for name in imports:
            if name.startswith(("/usr/lib/", "/System/Library/")):
                continue
            lib = source / Path(name).name
            needed.append(lib)
            prefix = "@executable_path/../Frameworks/" if binary == exe else "@loader_path/"
            args.extend(["-change", name, prefix + lib.name])
        subprocess.run(["llvm-install-name-tool", *args, binary], check=True)
    for lib in needed:
        target = dest / lib.name
        if not target.exists():
            shutil.copyfile(lib, target)
            pending.append(target)
