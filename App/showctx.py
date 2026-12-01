import io
def show(name, a, b):
    lines = io.open(name, encoding="utf-8").read().split("\n")
    print("=== %s %d-%d ===" % (name, a, b))
    for i in range(a-1, min(b, len(lines))):
        print("%4d| %s" % (i+1, lines[i]))
show("AppReleaseService.swift", 140, 168)
show("SupporterDirectory.swift", 86, 104)
show("HTTPSConfiguration.swift", 76, 96)
