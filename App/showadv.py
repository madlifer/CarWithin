import io
t = io.open("ReceiverViewController.swift", encoding="utf-8").read().split("\n")
for i, l in enumerate(t):
    if "func advancedSettingsPage" in l:
        for j in range(i, min(i+46, len(t))):
            print("%4d| %s" % (j+1, t[j]))
