import io
def show(name, a, b):
    lines = io.open(name, encoding="utf-8").read().split("\n")
    print("=== %s %d-%d ===" % (name, a, b))
    for i in range(a-1, min(b, len(lines))):
        print("%4d| %s" % (i+1, lines[i]))
show("PxcConnection.swift", 100, 128)
show("PxcConnection.swift", 55, 100)
show("CfmotoOutput.swift", 180, 212)
show("CfmotoOutput.swift", 278, 300)
