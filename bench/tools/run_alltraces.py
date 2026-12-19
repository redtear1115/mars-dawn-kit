import subprocess, time, sys
import os
W=os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
doc, layout, out, limit = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
x = subprocess.Popen(["xctrace","record","--template","Time Profiler","--all-processes","--time-limit",limit,"--output",out],
                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
time.sleep(6)
b = subprocess.run([f"{W}/.build/release/marsdawn-bench", doc, layout, "5", "20"], capture_output=True, text=True)
print(b.stdout.strip()[-600:])
print(x.communicate(timeout=120)[0][-300:])
