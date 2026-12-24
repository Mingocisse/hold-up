#include <assert.h>
#include <stdio.h>
#include "pad_logic.h"
static PadEvent at(PadTracker*t,float x,float y,double e){PadContact c={7,x,y};return pad_update(t,&c,1,e);}
static PadEvent up(PadTracker*t){return pad_update(t,0,0,1);}
int main(){PadTracker t={0};PadEvent e;
 float xs[]={.2,.5,.8};for(int r=0;r<2;r++)for(int c=0;c<3;c++){at(&t,xs[c],r?.2:.8,.3);e=up(&t);assert(e.kind==PAD_TAP&&e.zone==r*3+c);}
 at(&t,.2,.8,.3);at(&t,.8,.2,.4);e=up(&t);assert(e.zone==5);
 at(&t,.5,.8,.01);assert(up(&t).kind==PAD_IDLE);           /*resting*/
 at(&t,.5,.8,.01);at(&t,.8,.8,.3);assert(up(&t).zone==2);
 at(&t,.95,.3,.3);e=at(&t,.6,.5,.4);assert(e.kind==PAD_SLIDE&&e.zone==ZONE_RIGHT&&e.delta>.27&&e.delta<.29);assert(up(&t).kind==PAD_IDLE);
 at(&t,.05,.3,.3);e=at(&t,.05,.1,.4);assert(e.zone==ZONE_LEFT&&e.delta<0);up(&t);
 at(&t,.5,.8,.3);at(&t,.02,.8,.4);assert(up(&t).kind==PAD_IDLE); /*slid off*/
 PadContact two[2]={{9,.2,.2},{7,.5,.8}};at(&t,.5,.8,.3);pad_update(&t,two,2,.4);assert(t.zone==1);
 puts("logic ok");}
