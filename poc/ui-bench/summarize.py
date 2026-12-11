#!/usr/bin/env python3
"""Summarize Track U benchmarkData.json files as JSON lines."""
import json, sys

def pct(vals, p):
    if not vals: return None
    vals=sorted(vals); k=(len(vals)-1)*p/100; lo=int(k); hi=min(lo+1,len(vals)-1); f=k-lo
    return vals[lo]*(1-f)+vals[hi]*f

def flat(metric):
    out=[]
    for run in (metric or {}).get('runs') or []:
        if isinstance(run,list): out.extend(run)
        else: out.append(run)
    return [float(x) for x in out]

for path in sys.argv[1:]:
    data=json.load(open(path))
    for b in data.get('benchmarks',[]):
        metrics={**{k:v for k,v in (b.get('metrics') or {}).items()}, **{k:v for k,v in (b.get('sampledMetrics') or {}).items()}}
        row={'file':path,'test':f"{b.get('className','?').split('.')[-1]}_{b.get('name','?')}"}
        for key in ('frameDurationCpuMs','frameOverrunMs'):
            vals=flat(metrics.get(key))
            if vals:
                row[key]={'p50':pct(vals,50),'p90':pct(vals,90),'p99':pct(vals,99),'max':max(vals),'n':len(vals)}
                if key=='frameOverrunMs': row['jankyPct']=100*sum(1 for x in vals if x>0)/len(vals)
        for key in ('timeToInitialDisplayMs','timeToFullDisplayMs'):
            vals=flat(metrics.get(key))
            if vals: row[key]={'p50':pct(vals,50),'p99':pct(vals,99),'n':len(vals)}
        print(json.dumps(row,ensure_ascii=False))
