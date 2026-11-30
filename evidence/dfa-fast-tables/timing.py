import subprocess,sys,time,statistics,json,shlex
runs=int(sys.argv[1]); cmds=sys.argv[2:]; res={}
for c in cmds:
    a=shlex.split(c)
    for _ in range(2): subprocess.run(a,stdout=subprocess.PIPE)
    ts=[]
    for _ in range(runs):
        t=time.perf_counter(); p=subprocess.run(a,stdout=subprocess.PIPE); ts.append((time.perf_counter()-t)*1000)
    res[c]={"median_ms":statistics.median(ts),"min_ms":min(ts),"runs":ts}
    print(f"med {statistics.median(ts):7.1f} min {min(ts):7.1f}  {c}",flush=True)
json.dump(res,open(f"tm_{int(time.time())}.json","w"),indent=1)
