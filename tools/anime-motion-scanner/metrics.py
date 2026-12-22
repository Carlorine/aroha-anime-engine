"""Summarize sequential full-episode surveys, separating holds from skipped motion."""
from pathlib import Path
import csv
import sys
import numpy as np


def read(path):
    p = np.atleast_1d(np.genfromtxt(path, delimiter=",", names=True)).view(np.recarray)
    assert np.all(p.right == np.arange(1,len(p)+1)) and np.all(p.dt > 0)
    return p


def masks(p):
    cut = (p.y > 36) | (p.c > 20) | ((p.y+p.c > 18) & (p.hist > .4))
    still = (p.y < .9) & (p.c < .7) & (p.tiles == 0)
    rt_cut = p.rtY+p.rtC > 20
    rt_still = (p.rtY < .9) & (p.rtC < .7) & (p.tiles == 0)
    return cut, still, rt_cut, rt_still


def summarize(path):
    p=read(path)
    cut,still,rc,rs=masks(p)
    move=~(cut|still)
    pan=move & (p.fit >= .5) & ((p.dx!=0)|(p.dy!=0))
    local=move & ~pan & (p.tiles < .05)
    exact=p.exact==1
    assert not (exact & ~still).any()
    def pct(mask):
        return round(100*p.dt[mask].sum()/p.dt.sum(),3)
    starts=np.flatnonzero(np.r_[True,~still,True])
    gaps=np.diff(starts)
    fps=round(len(p)/p.t[-1],4)
    return dict(name=Path(path).stem, pairs=len(p), seconds=round(p.t[-1],3), fps=fps,
                exact=pct(exact), near=pct(still&~exact), local=pct(local), pan=pct(pan),
                other=pct(move&~(pan|local)), protected=pct(cut), heldPairs=int(still.sum()),
                hold2=int((gaps==2).sum()),hold3=int((gaps==3).sum()),hold12plus=int((gaps>=12).sum()),
                maxHoldFrames=int(gaps.max()),cutPairs=int(cut.sum()),rtCutPairs=int(rc.sum()),
                activePairs=int(move.sum()),rtActivePairs=int((~(rc|rs)).sum()),
                under5pct=int(local.sum()),onlyRT=int((rc&~cut).sum()),onlyOffline=int((cut&~rc).sum()),
                strictDoubled=pct(np.abs(p.dt*fps*2-2)<.01),
                tinyButKept=int(((p.y<.9)&(p.c<.7)&move).sum()))


if __name__=="__main__":
    rows=[summarize(p) for p in sys.argv[1:]]
    writer=csv.DictWriter(sys.stdout,fieldnames=list(rows[0]))
    writer.writeheader()
    writer.writerows(rows)
