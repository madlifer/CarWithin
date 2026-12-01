import io
def show(name, a, b):
    lines = io.open(name, encoding="utf-8").read().split("\n")
    print("=== %s %d-%d ===" % (name, a, b))
    for i in range(a-1, min(b, len(lines))):
        print("%4d| %s" % (i+1, lines[i]))
show("PxcConnection.swift", 130, 200)
show("TailingSocket.swift", 36, 70)
show("TailingSocket.swift", 205, 240)
