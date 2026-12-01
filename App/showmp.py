import io
lines = io.open("MotorcycleProfile.swift", encoding="utf-8").read().split("\n")
for i in range(55, min(95, len(lines))):
    print("%4d| %s" % (i+1, lines[i]))
