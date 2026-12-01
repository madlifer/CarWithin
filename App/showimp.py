import io
for name in ["TailingSocket.swift", "PxcConnection.swift", "CfmotoOutput.swift"]:
    head = io.open(name, encoding="utf-8").read().split("\n")[:12]
    print("=== %s ===" % name)
    for l in head:
        if l.strip().startswith("import") or l.strip() == "":
            print("  ", l)
