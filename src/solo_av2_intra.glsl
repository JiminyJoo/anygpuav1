// Closed-loop intra coding on wavefronts of 16x16 units. A unit is coded as
// one 16x16 block or four 8x8 blocks, whichever costs less.
const uint M_DC=0u,M_SMOOTH=1u,M_SMOOTH_V=2u,M_SMOOTH_H=3u,M_PAETH=4u,M_V=5u,M_H=6u,INTRA_MODES=7u;
const uint IN_=STAGE==S_INTRA?1u:0u;
// Planes are packed as Y 16x16, U 8x8, V 8x8.
shared int iSrc[IN_*384u+1u],iRec[IN_*768u+1u],iLev[IN_*768u+1u],iWork[IN_*384u+1u],iPred[IN_*384u+1u];
shared int iTop[IN_*3u*20u+1u],iLeft[IN_*3u*20u+1u],iCorner[IN_*3u+1u];
shared int iDc[3];
shared uint iCost[IN_*14u+1u],iMode[IN_*2u+1u],iEob[IN_*3u+1u],iDist,iBits;
shared uint iEobs[IN_*24u+1u],iModes[IN_*16u+1u],iTotal[IN_*2u+1u],iNeighbour;

uint planeOffset(uint pl){return pl==0u?0u:192u+64u*pl;}
uint planeWidth(uint pl){return pl==0u?16u:8u;}

int smoothWeight(int n,int k){
    int at=n==4?0:n<=16?4:20;
    return SMOOTH[at+k];
}
// Prediction of pixel (x,y) in an n x n block from the shared edges.
int intraPixel(uint mode,uint pl,int x,int y,int n,bool hasTop,bool hasLeft,int dc){
    int e=int(pl)*20;
    if(mode==M_DC)return dc;
    int t=iTop[e+x],l=iLeft[e+y];
    if(mode==M_V)return t;
    if(mode==M_H)return l;
    if(mode==M_PAETH){
        if(!hasTop)return hasLeft?l:128;
        if(!hasLeft)return t;
        int c=iCorner[pl],b=l+t-c,dl=abs(l-b),dt=abs(t-b),dc_=abs(c-b);
        return dl<=dt && dl<=dc_?l:dt<=dc_?t:c;
    }
    int lg=findMSB(n),right=iTop[e+n],bottom=iLeft[e+n];
    int v=bottom+(((t-bottom)*(n-1-y)+(n>>1))>>lg);
    v+=((t-v)*smoothWeight(n,y)+32)>>6;
    if(mode==M_SMOOTH_V)return v;
    int h=right+(((l-right)*(n-1-x)+(n>>1))>>lg);
    h+=((l-h)*smoothWeight(n,x)+32)>>6;
    return mode==M_SMOOTH_H?h:(v+h+1)>>1;
}
int edgeAverage(uint pl,int n,bool hasTop,bool hasLeft){
    int e=int(pl)*20,sum=0;
    if(!hasTop && !hasLeft)return 128;
    for(int k=0;k<n;k++)sum+=(hasTop?iTop[e+k]:0)+(hasLeft?iLeft[e+k]:0);
    int lg=findMSB(n);
    return hasTop && hasLeft?(sum+n)>>(lg+1):(sum+(n>>1))>>lg;
}
// Reconstructed neighbour, from this unit's trial or from the picture.
int neighbour(uint pl,ivec2 unit,int x,int y){
    if(x>=unit.x && y>=unit.y){
        int w=int(planeWidth(pl));
        return iRec[planeOffset(pl)+uint((y-unit.y)*w+x-unit.x)];
    }
    return pixel(F_REC,pl,uint(x),uint(y));
}
ivec4 whtRow(ivec4 row){
    ivec4 pairs=row.xxzz+row.yyww*ivec4(1,-1,1,-1);
    return pairs.xyxy+pairs.zwzw*ivec4(1,1,-1,-1);
}
uint satd4(ivec4 x0,ivec4 x1,ivec4 x2,ivec4 x3){
    ivec4 a=whtRow(x0),b=whtRow(x1),c=whtRow(x2),d=whtRow(x3);
    // |x+y| + |x-y| = 2 max(|x|, |y|). The factor two cancels
    // the conventional 4x4 SATD scale.
    ivec4 z=max(abs(a+b),abs(c+d))+max(abs(a-b),abs(c-d));
    return uint(z.x+z.y+z.z+z.w);
}

void loadEdges(uint lane,uvec2 cell,uvec2 at,int n,bool hasTop,bool hasLeft,bool aboveRight,bool belowLeft,bool leftReady){
    // Edges for all planes; index n holds the far corner of smooth modes.
    if(lane<35u){
        uint pl=lane<17u?0u:lane<26u?1u:2u,i=pl==0u?lane:lane-8u-9u*pl;
        if(i>uint(n>>(pl==0u?0:1)))return;
        int m=n>>(pl==0u?0:1),e=int(pl)*20,k=int(i);
        ivec2 unit=ivec2(cell*8u)>>(pl==0u?0:1),o=ivec2(at)>>(pl==0u?0:1);
        int top,left;
        if(hasTop)top=neighbour(pl,unit,o.x+(k<m || aboveRight?k:m-1),o.y-1);
        else top=hasLeft?neighbour(pl,unit,o.x-1,o.y):127;
        if(hasLeft)left=neighbour(pl,unit,o.x-1,o.y+(k<m || (belowLeft && leftReady)?k:m-1));
        else left=hasTop?neighbour(pl,unit,o.x,o.y-1):129;
        iTop[e+k]=top;iLeft[e+k]=left;
        if(k==0){
            iCorner[pl]=hasTop && hasLeft?neighbour(pl,unit,o.x-1,o.y-1):hasLeft?left:hasTop?top:128;
        }
    }
}

// Codes one block of the unit: "opt" selects the trial buffers (0: 8x8 split,
// 1: 16x16), (bx,by) the luma offset inside the unit and lg log2 of the size.
void intraBlock(uint opt,uvec2 cell,uvec2 b,uint lg,uvec4 tile,int dq){
    uint lane=gl_LocalInvocationID.x;
    int n=1<<lg;
    uvec2 at=cell*8u+b;
    uvec2 here=at/8u;
    uint span=uint(n)/8u;
    bool hasTop=here.y>tile.y,hasLeft=here.x>tile.x;
    bool aboveRight=hasTop && codedBefore(ivec2(here)+ivec2(span,-1),here,tile);
    bool belowLeft=hasLeft && codedBefore(ivec2(here)+ivec2(-1,span),here,tile);
    // A coded below-left block outside the unit may belong to a later
    // wavefront, so modes that would read it are not used there.
    bool leftReady=!belowLeft || (lg==3u && b.y==0u);
    loadEdges(lane,cell,at,n,hasTop,hasLeft,aboveRight,belowLeft,leftReady);
    if(lane<14u)iCost[lane]=0u;
    if(lane<3u)iEob[lane]=0u;
    if(lane==0u){iDist=0u;iBits=0u;}
    barrier();
    if(lane<3u)iDc[lane]=edgeAverage(lane,lane==0u?n:n/2,hasTop,hasLeft);
    barrier();
    // Split the work among two 32-lane groups. All lanes in each group
    // evaluate the same mode, avoiding divergent predictor selection.
    uint side=uint(n)/4u,half_=side/2u,lumaTasks=side*side,task=lane&31u;
    if(task<lumaTasks+half_*half_*2u){
        bool luma=task<lumaTasks;
        uint r=luma?task:task-lumaTasks,pl=luma?0u:1u+(r&1u),s=luma?side:half_,sh=luma?0u:1u,w=planeWidth(pl);
        if(!luma)r>>=1;
        ivec2 q=ivec2(r%s,r/s)*4;
        int m=n>>sh,dc=iDc[pl];
        uint org=planeOffset(pl)+((b.y>>sh)+uint(q.y))*w+(b.x>>sh)+uint(q.x);
        ivec4 px[4];
        [[unroll]] for(uint y=0u;y<4u;y++){
            uint o=org+y*w;
            px[y]=ivec4(iSrc[o],iSrc[o+1u],iSrc[o+2u],iSrc[o+3u]);
        }
        for(uint mode=lane>>5;mode<INTRA_MODES;mode+=2u){
            ivec4 d[4];
            [[unroll]] for(int y=0;y<4;y++)
                [[unroll]] for(int x=0;x<4;x++)d[y][x]=px[y][x]-intraPixel(mode,pl,q.x+x,q.y+y,m,hasTop,hasLeft,dc);
            atomicAdd(iCost[(luma?0u:INTRA_MODES)+mode],satd4(d[0],d[1],d[2],d[3]));
        }
    }
    barrier();
    if(lane==0u){
        uint lambda=lambdaSAD(dq),best=0xffffffffu,pick=0u;
        for(uint m=0u;m<INTRA_MODES;m++){
            if(!leftReady && (m==M_SMOOTH || m==M_SMOOTH_V))continue;
            // Price the two axis predictors close to the front of the mode list.
            uint c=iCost[m]*256u+lambda*(m==M_DC?1u:m<M_V?3u:2u);
            if(c<best){best=c;pick=m;}
        }
        iMode[0]=pick;
        best=0xffffffffu;uint uv=0u;
        for(uint m=0u;m<INTRA_MODES;m++){
            if(!leftReady && (m==M_SMOOTH || m==M_SMOOTH_V))continue;
            if(m>=M_V && m!=pick)continue;   // other directions need escape bits
            uint c=iCost[INTRA_MODES+m]*256u+lambda*(m==pick?1u:m==M_DC?2u:4u);
            if(c<best){best=c;uv=m;}
        }
        iMode[1]=uv;
    }
    barrier();
    // Prediction and residual.
    uint area=uint(n*n);
    for(uint t=lane;t<area*3u/2u;t+=GX){
        uint pl=t<area?0u:t<area*5u/4u?1u:2u,sh=pl==0u?0u:1u;
        uint r=pl==0u?t:t-area-(pl-1u)*area/4u;
        int m=n>>sh,x=int(r)%m,y=int(r)/m;
        uint w=planeWidth(pl),pos=planeOffset(pl)+((b.y>>sh)+uint(y))*w+(b.x>>sh)+uint(x);
        int v=intraPixel(iMode[min(pl,1u)],pl,x,y,m,hasTop,hasLeft,iDc[pl]);
        iPred[pos]=v;iWork[pos]=iSrc[pos]-v;
    }
    barrier();
    // Lanes 0..n-1 transform luma lines, the next n chroma lines.
    bool active_=lane<uint(2*n);
    uint pl=lane<uint(n)?0u:lane<uint(n+n/2)?1u:2u;
    uint sh=pl==0u?0u:1u,line=pl==0u?lane:pl==1u?lane-uint(n):lane-uint(n+n/2);
    int m=n>>sh;
    uint tl=lg-sh,w=planeWidth(pl),org=planeOffset(pl)+(b.y>>sh)*w+(b.x>>sh);
    if(active_){
        int s=int(tl)-1;
        FORWARD16(tl,iWork[org+k*w+line],iWork[org+k*w+line]=(dctLine[k]+((1<<s)>>1))>>s;)
    }
    barrier();
    if(active_){
        uint bits=0u,last=0u;
        FORWARD16(tl,iWork[org+line*w+k],
            int l=quantize(dctLine[k],dq,roundingZone(int(k),int(line),true));
            iLev[opt*384u+org+line*w+k]=l;
            if(l!=0){last=max(last,uint(scanIndex(int(k),int(line),m))+1u);bits+=levelBits(l);}
        )
        if(last!=0u)atomicMax(iEob[pl],last);
        if(!FAST || INTRA_P)atomicAdd(iBits,bits);
    }
    barrier();
    ivec2 shift=DCT_SHIFT[tl-2u];
    if(active_){
        INVERSE16(tl,dequantize(iLev[opt*384u+org+line*w+k],dq,tl),
            iWork[org+line*w+k]=clamp((dctLine[k]+((1<<shift.x)>>1))>>shift.x,-32768,32767);)
    }
    barrier();
    if(active_){
        uint dist=0u;
        INVERSE16(tl,iWork[org+k*w+line],
            uint pos=org+k*w+line;
            int v=clamp(iPred[pos]+((dctLine[k]+((1<<shift.y)>>1))>>shift.y),0,255);
            int d=v-iSrc[pos];
            iRec[pos]=v;dist+=uint(d*d);
        )
        if(!FAST || INTRA_P)atomicAdd(iDist,dist);
    }
    barrier();
    if(lane==0u){
        uint e=opt*12u+((b.y>>3)*2u+(b.x>>3))*3u;
        uint bits=iBits+8u*(opt==1u?6u:7u);
        for(uint k=0u;k<3u;k++){
            iEobs[e+k]=iEob[k];
            // Zero runs cost less than one bit per position.
            if(iEob[k]!=0u)bits+=iEob[k]*4u+24u;
        }
        iModes[opt*8u+((b.y>>3)*2u+(b.x>>3))*2u]=iMode[0];
        iModes[opt*8u+((b.y>>3)*2u+(b.x>>3))*2u+1u]=iMode[1];
        uint J=iDist+mulShift8(lambdaSSE(dq,16u),bits/8u);
        iTotal[opt]=min(iTotal[opt]+J,0x7fffffffu);
    }
    barrier();
}

void codeIntra(){
    uint lane=gl_LocalInvocationID.x;
    uint ti=gl_WorkGroupID.y;
    uvec4 tile=tileBounds(ti%TILE_COLS,ti/TILE_COLS);
    uint ly=gl_WorkGroupID.x;
    if(2u*ly>p.wave || (!INTRA_P && isInter()))return;
    uvec2 cell=tile.xy+2u*uvec2(p.wave-2u*ly,ly);
    if(cell.x>=tile.z || cell.y>=tile.w)return;
    int dq=int(a[CTRL+C_DQ]);
    bool trial=isInter();
    uint interCost=0u;
    if(trial){
        if(cell.x+1u>=CW || cell.y+1u>=CH || blkSize(blockAt(cell))>1u)return;
        interCost=a[PRED+cellIndex(cell)];
        if(blkSize(blockAt(cell))==0u)for(uint j=1u;j<4u;j++)
            interCost+=a[PRED+cellIndex(cell)+j%2u+(j/2u)*STRIDE];
        if(interCost<mulShift8(lambdaSSE(dq,16u),125u))return;
    }
    for(uint t=lane;t<384u;t+=GX){
        uint pl=t<256u?0u:t<320u?1u:2u,w=planeWidth(pl),r=t-planeOffset(pl);
        uvec2 o=cell*(pl==0u?8u:4u);
        iSrc[t]=pixel(F_SRC,pl,o.x+r%w,o.y+r/w);
    }
    if(lane<2u)iTotal[lane]=0u;
    if(lane<24u)iEobs[lane]=0u;
    barrier();
    bool whole=cell.x+2u<=CW && cell.y+2u<=CH;
    if(!whole && lane==0u)iTotal[1]=0xffffffffu;
    // Trial 0 codes one 16x16 block and moves its pixels to the second half of
    // iRec; trials 1 to 4 code the 8x8 blocks.
    for(uint k=whole?0u:1u;k<(trial || (whole && FAST)?1u:5u);k++){
        uvec2 b=k==0u?uvec2(0u):uvec2((k-1u)&1u,(k-1u)>>1);
        if(cell.x+b.x>=CW || cell.y+b.y>=CH)continue;
        intraBlock(k==0u?1u:0u,cell,b*8u,k==0u?4u:3u,tile,dq);
        if(k==0u && !trial && !FAST){
            for(uint t=lane;t<384u;t+=GX)iRec[384u+t]=iRec[t];
            barrier();
        }
    }
    if(trial && iTotal[1]+mulShift8(lambdaSSE(dq,16u),5u)>=interCost)return;
    uint opt=trial || (whole && FAST) || iTotal[1]<=iTotal[0]?1u:0u;
    barrier();
    // Commit pixels, levels and block data of the winner.
    for(uint t=lane;t<96u;t+=GX){
        uint pl=t<64u?0u:t<80u?1u:2u,w=planeWidth(pl),r=(t*4u)-planeOffset(pl),pos=t*4u;
        uvec2 o=cell*(pl==0u?8u:4u)+uvec2(r%w,r/w);
        uint word=0u;
        for(uint k=0u;k<4u;k++)word|=uint(iRec[(trial || FAST?0u:opt*384u)+pos+k])<<(8u*k);
        a[pixelWord(F_REC,pl,o.x,o.y)]=word;
        a[levelWord(pl,o.x,o.y)]=packLevels(iLev[opt*384u+pos],iLev[opt*384u+pos+1u]);
        a[levelWord(pl,o.x+2u,o.y)]=packLevels(iLev[opt*384u+pos+2u],iLev[opt*384u+pos+3u]);
    }
    if(lane<4u){
        uvec2 c=cell+uvec2(lane&1u,lane>>1);
        if(c.x<CW && c.y<CH){
            uint s=opt==1u?0u:lane,e=opt*12u+s*3u;
            uint dc=uint(sign(iLev[opt*384u+(opt==1u?0u:(lane>>1)*128u+(lane&1u)*8u)])+1);
            // Sign class of the DC level: 0 none, 1 positive, 2 negative.
            dc=dc==1u?0u:dc==2u?1u:2u;
            a[BLK+cellIndex(c)]=opt|(iModes[opt*8u+s*2u]<<4)|(iModes[opt*8u+s*2u+1u]<<8);
            a[EOB+cellIndex(c)]=iEobs[e]|(iEobs[e+1u]<<11)|(iEobs[e+2u]<<20)|(dc<<30);
            a[MV+cellIndex(c)]=0u;
        }
    }
}
