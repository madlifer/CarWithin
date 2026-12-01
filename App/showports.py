import io
t = io.open("PxcConnection.swift", encoding="utf-8").read()
i = t.find("struct PortPlan")
print(t[i:i+700] if i>=0 else "NO PortPlan")
