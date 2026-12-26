// Motion vector candidate list of the single reference, and the cheapest way
// to code each block's vector with it. Vectors are 1/8 pel.
ivec2 cand[6];
uint candCount=0u,candSteps=0u;
void addCandidate(ivec2 v){
    if(candCount>=6u)return;
    if(candSteps<16u){
        for(uint i=0u;i<candCount;i++)if(cand[i]==v){candSteps+=i+1u;return;}
        candSteps+=candCount;
    }
    cand[candCount++]=v;
}
void addSpatial(uvec2 c){if(candCount<6u && (a[BLK+cellIndex(c)]&(BLK_INTER|BLK_GOLD))==BLK_INTER)addCandidate(unpackMv(a[MV+cellIndex(c)]));}
void buildCandidates(uvec2 c,uint n,uvec4 tile){
    bool left=c.x>tile.x,top=c.y>tile.y,edge=(c.y&7u)==0u;
    uint r=c.x+n-1u,b=c.y+n-1u;
    ivec2 ci=ivec2(c),ni=ivec2(n);
    if(left)addSpatial(uvec2(c.x-1u,b));
    if(top)addSpatial(uvec2(r,c.y-1u));
    if(left)addSpatial(uvec2(c.x-1u,c.y));
    if(top && (!edge || n>1u))addSpatial(uvec2(c.x,c.y-1u));
    if(left && ((c.y+n)&7u)!=0u && c.y+n<tile.w && ((c.x&7u)==0u || codedBefore(ci+ivec2(-1,ni.y),c,tile)))
        addSpatial(uvec2(c.x-1u,c.y+n));
    if(top && c.x+n<tile.z && (edge || (((c.x+n)&7u)!=0u && codedBefore(ci+ivec2(ni.x,-1),c,tile))))
        addSpatial(uvec2(c.x+n,c.y-1u));
    if(top && left)addSpatial(c-1u);
    if(left && c.x>=tile.x+2u){
        // A second column, unless it only repeats the first one's block.
        uint nb=blkSize(a[BLK+cellIndex(uvec2(c.x-1u,b))]),fb=blkSize(a[BLK+cellIndex(uvec2(c.x-2u,b))]);
        if(fb==0u || fb!=nb)addSpatial(uvec2(c.x-2u,b));
        nb=blkSize(a[BLK+cellIndex(uvec2(c.x-1u,c.y))]);fb=blkSize(a[BLK+cellIndex(uvec2(c.x-2u,c.y))]);
        if(fb==0u || fb!=nb)addSpatial(uvec2(c.x-2u,c.y));
    }
    // Clamp to the picture surroundings; positions in 4-pixel units.
    ivec2 lo=-(ci*2+ni*2+4)*32,hi=(ivec2(CW,CH)*2-ci*2+4)*32;
    for(uint i=0u;i<candCount;i++)cand[i]=clamp(cand[i],lo,hi);
    if(candCount<6u){
        addCandidate(ivec2(0));
        if(n>4u && candCount>=2u && candCount<6u){
            // Large blocks mix the components of the first vectors.
            ivec2 mixed[6];
            uint m=candCount==2u?2u:6u;
            ivec2 x0=cand[0],x1=cand[1],x2=cand[2];
            mixed[0]=ivec2(x1.x,x0.y);mixed[1]=ivec2(x0.x,x1.y);
            mixed[2]=ivec2(x2.x,x0.y);mixed[3]=ivec2(x0.x,x2.y);
            mixed[4]=ivec2(x2.x,x1.y);mixed[5]=ivec2(x1.x,x2.y);
            for(uint i=0u;i<m && candCount<6u;i++)addCandidate(mixed[i]);
        }
    }
    while(candCount<6u)cand[candCount++]=ivec2(0);
}
uint differenceBits(ivec2 d){
    uint s=uint(abs(d.x)+abs(d.y)),k=s<2u?0u:log2u(s);
    return s==0u?3u:3u+k+k/2u+(d.x!=0?1u:0u)+(d.y!=0?1u:0u)+min(s,3u);
}
void predictMotion(){
    uint id=gl_GlobalInvocationID.x+gl_WorkGroupID.y*gl_NumWorkGroups.x*GX;
    uvec2 c=uvec2(id%STRIDE,id/STRIDE);
    if(c.x>=CW || c.y>=CH || blockOrigin(c)!=c || !isInter())return;
    // Only colocated, zero-motion GLOBAL blocks use the second reference.
    // Their projected candidates for LAST are zero, already supplied by GMV.
    if((blockAt(c)&(BLK_GOLD|BLK_INTER))!=BLK_INTER){a[PRED+id]=P_GLOBAL;return;}
    candCount=0u;candSteps=0u;
    uint n=1u<<blkSize(a[BLK+cellIndex(c)]);
    buildCandidates(c,n,tileAt(c));
    ivec2 v=unpackMv(a[MV+cellIndex(c)]);
    uint word=P_NEW,diff=0u,best=0xffffffffu;
    if(v==ivec2(0)){word=P_GLOBAL;best=3u;}
    for(uint i=0u;i<=MAX_DRL;i++){
        ivec2 d=(v-cand[i])/2;
        uint cost=min(i+1u,MAX_DRL)+(d==ivec2(0)?1u:2u+differenceBits(d));
        if(cost<best){
            best=cost;word=(d==ivec2(0)?P_NEAR:P_NEW)|(i<<2);
            diff=(uint(d.x)&0xffffu)|(uint(d.y)<<16);
        }
    }
    a[PRED+cellIndex(c)]=word;a[DIFF+cellIndex(c)]=diff;
}
