// Block syntax and coefficients as range coder tokens.
//   adaptive symbol: cdf offset << 6 | N << 3 | symbol, N = largest symbol
//   bypass bits:     1 << 31 | count << 26 | value, count <= 26
uint tokenBase=0u,tokenCount=0u;
void putSymbol(uint cdf,uint n,uint s){a[tokenBase+tokenCount]=(cdf<<6)|(n<<3)|s;tokenCount++;}
void putBool(uint cdf,uint s){putSymbol(cdf,1u,s);}
void putBits(uint n,uint v){if(n!=0u){a[tokenBase+tokenCount]=0x80000000u|(n<<26)|v;tokenCount++;}}


// Contexts of a partition node with the given width and height (log2 of cells).
uint partitionContext(uvec2 c,uint lw,uint lh,uvec4 tile){
    uint ctx=0u;
    if(c.y>tile.y && blkSize(blockAt(c-uvec2(0u,1u)))<lw)ctx|=1u;
    if(c.x>tile.x && blkSize(blockAt(c-uvec2(1u,0u)))<lh)ctx|=2u;
    return ctx;
}
void putSplit(uvec2 c,uint lw,uint lh,uvec4 tile,uint split){
    putBool(C_PART_SPLIT+2u*(partitionContext(c,lw,lh,tile)+4u*max(lw,lh)),split);
}
void putDirection(uvec2 c,uint lw,uint lh,uvec4 tile,uint vertical){
    uint kind=lw==lh?(lw==3u?6u:lw==2u?3u:0u):lw>lh?(lw==3u?5u:2u):(lh==3u?4u:1u);
    putBool(C_PART_DIR+2u*(partitionContext(c,lw,lh,tile)+4u*kind),vertical);
}
// Every quadtree split is a horizontal split followed by two vertical ones;
// at picture edges the direction may be implied by the missing half.
void putPartition(uvec2 c,uint size,uvec4 tile){
    for(uint l=3u;l>size;l--){
        uvec2 o=(c>>l)<<l;
        uint h=1u<<(l-1u);
        if(c.x!=o.x || (c.y!=o.y && c.y!=o.y+h))continue;
        bool haveH=o.x+h<CW,haveV=o.y+h<CH,first=c.y==o.y;
        if(haveH || !haveV){
            // Horizontal first.
            if(first && haveV){putSplit(c,l,l,tile,1u);putDirection(c,l,l,tile,0u);}
            bool lower=l<2u || c.y+h/2u<CH;      // both halves of the strip exist
            if(haveH && lower){putSplit(c,l,l-1u,tile,1u);putDirection(c,l,l-1u,tile,1u);}
            else if(haveH && 2u*CH>2u*c.y+h/2u)putDirection(c,l,l-1u,tile,1u);
        }else if(first){
            // Only the left half exists: vertical first, then one strip.
            bool right=l<2u || c.x+h/2u<CW;
            if(right){putSplit(c,l-1u,l,tile,1u);putDirection(c,l-1u,l,tile,0u);}
            else if(2u*CW>2u*c.x+h/2u)putDirection(c,l-1u,l,tile,0u);
        }
    }
    putSplit(c,size,size,tile,0u);
}

// Mode list index for V (17) or H (45) given the directional neighbours.
uint directionIndex(bool horizontal,uint leftMode,uint aboveMode,bool large){
    bool ln=leftMode==M_V || leftMode==M_H,an=aboveMode==M_V || aboveMode==M_H;
    uint self=horizontal?M_H:M_V;
    if(!ln && !an)return horizontal?6u:5u;
    uint first=ln?leftMode:aboveMode;
    if(first==self)return 5u;
    if(ln && an && aboveMode==self)return 6u;
    return large?14u:6u;
}
void putIntraModes(uvec2 c,uint b,uvec4 tile){
    uint n=1u<<blkSize(b),mode=blkY(b),uv=blkUV(b);
    uint left=c.x>tile.x?blkY(blockAt(uvec2(c.x-1u,c.y+n-1u))):0u;
    uint above=c.y>tile.y?blkY(blockAt(uvec2(c.x+n-1u,c.y-1u))):0u;
    bool dir=mode>=M_V;
    uint idx=dir?directionIndex(mode==M_H,left,above,n>1u):mode;
    if(idx>=13u){
        putSymbol(C_INTRA_Y_SET,3u,1u);
        putBits(4u,idx-13u);
    }else{
        uint ctx=(left>=M_V?1u:0u)+(above>=M_V?1u:0u);
        putSymbol(C_INTRA_Y_SET,3u,0u);
        putSymbol(C_INTRA_Y_IDX0+8u*ctx,7u,min(idx,7u));
        if(idx>=7u)putSymbol(C_INTRA_Y_IDX1+8u*ctx,5u,idx-7u);
    }
    uint u=dir?(uv>=M_V?0u:uv+1u):uv;
    putSymbol(C_INTRA_UV_MODE+(dir?8u:0u),7u,u);
}

const uint P_NEAR=0u,P_GLOBAL=1u,P_NEW=2u;
// Unsigned value below "limit" in a truncated binary code.
void putUniform(uint v,uint limit){
    uint l=log2u(limit)+1u,m=(1u<<l)-limit;
    if(v<m)putBits(l-1u,v);
    else{putBits(l-1u,(v+m)>>1);putBits(1u,(v+m)&1u);}
}
void putMotionDifference(ivec2 d){                 // quarter pel, (x,y)
    uvec2 m=uvec2(abs(d));
    uint shell=m.x+m.y,k=shell<2u?0u:log2u(shell);
    uint offset=shell-(k==0u?0u:1u<<k);
    if(k>=8u){putBool(C_SHELL_SET,1u);putSymbol(C_SHELL_UPPER,N_SHELL_UPPER,k-8u);}
    else{putBool(C_SHELL_SET,0u);putSymbol(C_SHELL_LOWER,N_SHELL_LOWER,k);}
    if(k<2u)putBool(C_SHELL_OFFSET_LOW+2u*k,offset);
    else if(k==2u){
        putBool(C_SHELL_OFFSET_CL2,min(offset,1u));
        if(offset>=1u)putBits(1u,min(offset-1u,1u));
        if(offset>=2u)putBits(1u,offset-2u);
    }else for(uint i=0u;i<k;i++)putBool(C_SHELL_OFFSET_HI+2u*i,(offset>>i)&1u);
    if(shell==0u)return;
    uint pair=min(m.x,m.y);
    if(shell>=2u){
        putBool(C_COL_COMPONENT,min(pair,1u));
        if(pair>=1u && shell>=4u){
            putBool(C_COL_COMPONENT+2u,min(pair-1u,1u));
            if(pair>=2u && shell>=6u)putUniform(pair-2u,(shell>>1)-1u);
        }
    }
    if(2u*pair!=shell)putBool(C_COL_INDEX+2u*min(k,3u),m.y==pair?1u:0u);
    if(d.y!=0)putBits(1u,d.y<0?1u:0u);
    if(d.x!=0)putBits(1u,d.x<0?1u:0u);
}
// The first two cross-superblock neighbours. Along a tile boundary
// both positions can be on one edge, even in the same block.
uvec2 neighbours(uvec2 c,uint n,uvec4 tile){
    bool l=c.x>tile.x,t=c.y>tile.y;
    uint x=l?blockAt(uvec2(c.x-1u,c.y+n-1u)):t?blockAt(uvec2(c.x+n-1u,c.y-1u)):0u;
    uint y=l && t?blockAt(uvec2(c.x+n-1u,c.y-1u)):l?blockAt(c-uvec2(1,0)):t?blockAt(c-uvec2(0,1)):0u;
    return uvec2(x,y);
}
int refVote(uint b){return (b&BLK_INTER)==0u?0:(b&BLK_GOLD)!=0u?-1:1;}
uint matchMode(uvec2 c,uint ref){
    if((blockAt(c)&(BLK_INTER|BLK_GOLD))!=ref)return 0u;
#ifdef AV2_DECODER
    if(CACHE_TILE)return ((tileMeta[cachedIndex(c)].x>>13)&3u)==P_NEW?3u:1u;
#endif
    return (a[PRED+cellIndex(blockOrigin(c))]&3u)==P_NEW?3u:1u;
}
void putInterModes(uvec2 c,uint b,uvec4 tile){
    uint n=1u<<blkSize(b),ref=b&(BLK_INTER|BLK_GOLD);
    uvec2 nb=neighbours(c,n,tile);
    uint intra=uint((nb.x&BLK_INTER)==0u)+uint((nb.y&BLK_INTER)==0u);
    if(c==tile.xy)intra=0u;
    putBool(C_INTRA+2u*(intra==2u?3u:intra),uint(ref!=0u));
    if(ref==0u){putIntraModes(c,b,tile);return;}
    uint skip=uint((nb.x&BLK_SKIP)!=0u)+uint((nb.y&BLK_SKIP)!=0u);
    putBool(C_SKIP_TXFM+2u*skip,uint((b&BLK_SKIP)!=0u));
    if(twoRefs()){
        uint vote=uint(clamp(1+refVote(nb.x)+refVote(nb.y),0,2));
        putBool(C_SINGLE_REF+2u*vote,uint((b&BLK_GOLD)==0u));
    }
    uint top=0u,left=0u;
    if(c.y>tile.y)top=matchMode(c-uvec2(0,1),ref)|matchMode(uvec2(c.x+n-1u,c.y-1u),ref);
    if(c.x>tile.x)left=matchMode(c-uvec2(1,0),ref)|matchMode(uvec2(c.x-1u,c.y+n-1u),ref);
    uint ctx=(top&1u)+(left&1u)+((top|left)&2u);
    uint pr=a[PRED+cellIndex(c)],mode=pr&3u,drl=(pr>>2)&7u;
    putSymbol(C_INTER_MODE+4u*ctx,2u,mode);
    if(mode==P_GLOBAL)return;
    for(uint k=0u;k<MAX_DRL;k++){
        putBool(C_DRL_IDX+2u*(min(k,2u)*5u+ctx),k<drl?1u:0u);
        if(k>=drl)break;
    }
    if(mode==P_NEW){
        int d=int(a[DIFF+cellIndex(c)]);
        putMotionDifference(ivec2(bitfieldExtract(d,0,16),d>>16));
    }
}
void codeModes(){
    uint id=gl_GlobalInvocationID.x+gl_WorkGroupID.y*gl_NumWorkGroups.x*GX;
    if(id>=CELLS)return;
    uint sb=id/64u;
    uvec2 c=uvec2(sb%SBW,sb/SBW)*8u+unmorton(id&63u);
    uint cid=id;
    tokenBase=T_MODES+cid*MODE_CAP;tokenCount=0u;
    if(c.x<CW && c.y<CH){
        uint b=blockAt(c);
        if(blockOrigin(c)==c){
            uvec4 tile=tileAt(c);
            putPartition(c,blkSize(b),tile);
            if(isInter())putInterModes(c,b,tile);else putIntraModes(c,b,tile);
        }
    }
    a[COUNTS+cid*4u]=tokenCount;
}

uint levelMag(uint pl,ivec2 o,int x,int y,int n){
    if(x>=n || y>=n)return 0u;
    return uint(abs(levelAt(pl,uint(o.x+x),uint(o.y+y))));
}
// Golomb-Rice style remainder with an adaptive parameter; "lead" bits (the
// sign) are merged in front of it.
void putRemainder(uint hr,inout uint average,uint lead,uint leadBits){
    uint m=log2u(clamp(average,2u,64u)),cmax=min(m+4u,6u),q=min(hr>>m,cmax);
    if(q<cmax)putBits(leadBits+q+1u+m,(((lead<<(q+1u))|1u)<<m)|(hr&((1u<<m)-1u)));
    else{
        // Exp-Golomb escape: a run of zeros, a one, then "len" bits.
        uint k=m+1u,v=hr-(cmax<<m)+(1u<<k),len=log2u(v);
        putBits(leadBits+cmax,lead<<cmax);
        putBits(len-k+1u,1u);
        putBits(len,v-(1u<<len));
    }
    average=(average+hr)>>1;
}
uint edgeCoded(uint pl,uvec2 c,uint n,bool above){
    // Any coded coefficients of this plane along one edge.
    uint sh=pl==1u?11u:20u,any_=0u;
    for(uint k=0u;k<n;k++){
        uvec2 q=above?uvec2(c.x+k,c.y-1u):uvec2(c.x-1u,c.y+k);
        any_|=(eobAt(q)>>sh)&511u;
    }
    return any_!=0u?1u:0u;
}
void codeCoefficients(){
    uint id=gl_GlobalInvocationID.x+gl_WorkGroupID.y*gl_NumWorkGroups.x*GX;
    uint pl=id%3u,cid=id/3u;
    if(cid>=CELLS)return;
    uint sb=cid/64u;
    uvec2 c=uvec2(sb%SBW,sb/SBW)*8u+unmorton(cid&63u);
    tokenCount=0u;
    tokenBase=pl==0u?T_Y+cid*Y_CAP:pl==1u?T_U+cid*C_CAP:T_V+cid*C_CAP;
    uint b=0u;
    bool live=c.x<CW && c.y<CH;
    if(live){b=blockAt(c);live=blockOrigin(c)==c && (b&BLK_SKIP)==0u;}
    if(!live){a[COUNTS+cid*4u+1u+pl]=0u;return;}
    uvec4 tile=tileAt(c);
    uint size=blkSize(b),cells=1u<<size,tx=size+(pl==0u?1u:0u),lg=tx+2u;   // tx: 0=4x4 .. 3=32x32
    int n=1<<lg;
    bool inter=(b&BLK_INTER)!=0u,hasTop=c.y>tile.y,hasLeft=c.x>tile.x;
    uint word=a[EOB+cellIndex(c)];
    uint coded=pl==0u?word&2047u:pl==1u?(word>>11)&511u:(word>>20)&511u;
    uint sctx=0u;
    if(pl!=0u)sctx=(hasTop?edgeCoded(pl,c,cells,true):0u)+(hasLeft?edgeCoded(pl,c,cells,false):0u);
    if(pl==2u)putBool(C_SKIP_V+2u*(sctx+(((word>>11)&511u)!=0u?6u:0u)),coded==0u?1u:0u);
    else putBool(C_SKIP+2u*((inter?50u:0u)+tx*10u+sctx+(pl==1u?6u:0u)),coded==0u?1u:0u);
    if(coded==0u){a[COUNTS+cid*4u+1u+pl]=tokenCount;return;}
    int eob=int(coded)-1;
    // End of block: bin, then offset inside the bin.
    uint bin=eob<2?uint(eob):log2u(uint(eob))+1u,ectx=pl!=0u?2u:inter?1u:0u;
    uint top=tx==0u?4u:tx==1u?6u:7u;
    uint cdf=tx==0u?C_EOB_BIN_16:tx==1u?C_EOB_BIN_64:tx==2u?C_EOB_BIN_256:C_EOB_BIN_1024;
    putSymbol(cdf+8u*ectx,top,min(bin,top));
    if(tx==2u && bin>=7u)putBits(1u,bin-7u);
    if(tx==3u && bin>=7u)putBits(2u,bin-7u);
    if(bin>1u){
        uint k=bin-2u;
        putBool(C_EOB_HI_BIT,(uint(eob)>>k)&1u);
        putBits(k,uint(eob)&((1u<<k)-1u));
    }
    if(inter && pl==0u){
        uint xy=(uint(eob)>>(min(tx,3u)+2u))+(uint(eob)&uint(n-1));
        uint tctx=xy<2u?1u:xy>uint(2*n-4)?2u:0u;
        putBool(C_TXTP_INTER_DCT_IDTX+2u*(tctx*4u+tx),1u);
    }
    ivec2 o=ivec2(c*(pl==0u?8u:4u));
    // Tokens from the last coefficient to DC along anti-diagonals.
    int low=pl==0u?10:1,d=0;
    while((d<n?(d+1)*(d+2)/2:n*n-(2*n-2-d)*(2*n-1-d)/2)<=eob)d++;
    int start=d<n?d*(d+1)/2:n*n-(2*n-1-d)*(2*n-d)/2;
    int x=eob-start+max(0,d-n+1),y=d-x;
    ivec2 last=ivec2(x,y);
    for(int i=eob;i>=0;i--){
        uint v=levelMag(pl,o,x,y,n),lim=i<low?5u:3u;
        uint hrctx=0u;
        if(i==eob){
            uint e=eob==0?0u:1u+(eob>(2<<(2u*tx))?1u:0u)+(eob>(4<<(2u*tx))?1u:0u);
            if(i<low)putSymbol(pl==0u?C_EOB_BASE_Y_TOK_LF+8u*(tx*4u+e):C_EOB_BASE_UV_TOK_LF+8u*e,4u,min(v,lim)-1u);
            else putSymbol(pl==0u?C_EOB_BASE_Y_TOK_HF+4u*(tx*3u+e-1u):C_EOB_BASE_UV_TOK_HF+4u*(e-1u),2u,min(v,lim)-1u);
            hrctx=i<low && eob>0?7u:0u;
        }else{
            uint r=levelMag(pl,o,x+1,y,n),u=levelMag(pl,o,x,y+1,n),q=levelMag(pl,o,x+1,y+1,n);
            uint sum=min(r,lim)+min(u,lim)+min(q,lim);
            if(pl==0u)sum+=min(levelMag(pl,o,x+2,y,n),lim)+min(levelMag(pl,o,x,y+2,n),lim);
            sum=(sum+1u)>>1;
            uint ctx;
            if(pl==0u){
                if(i<low)ctx=d==0?min(sum,8u):d<2?min(sum,6u)+9u:min(sum,4u)+16u;
                else ctx=min(sum,4u)+(d<6?0u:d<8?5u:10u);
                hrctx=min((min(r,5u)+min(u,5u)+min(q,5u)+1u)>>1,6u)+(i<low && d>0?7u:0u);
                if(i<low)putSymbol(C_BASE_Y_TOK_LF+8u*(tx*33u+ctx),5u,min(v,5u));
                else putSymbol(C_BASE_Y_TOK_HF+4u*(tx*20u+ctx),3u,min(v,3u));
            }else{
                ctx=min(sum,3u)+(pl==2u?4u:0u);
                hrctx=min((min(r,5u)+min(u,5u)+min(q,5u)+1u)>>1,3u);
                if(i<low)putSymbol(C_BASE_UV_TOK_LF+8u*ctx,5u,min(v,5u));
                else putSymbol(C_BASE_UV_TOK_HF+4u*ctx,3u,min(v,3u));
            }
        }
        if(v>=lim && (pl==0u || i>=low)){
            uint h=min(v-lim,3u);
            putSymbol(pl==0u?(i<low?C_BR_Y_TOK_LF:C_BR_Y_TOK_HF)+4u*hrctx:C_BR_UV_TOK_HF+4u*hrctx,3u,h);
        }
        // Previous scan position: smaller x, wrapping to the next diagonal.
        x--;y++;
        if(x<0 || y>=n){d--;x=min(d,n-1);y=d-x;}
    }
    // Signs and remainders in the same order.
    uint average=0u;
    x=last.x;y=last.y;d=x+y;
    for(int i=eob;i>=0;i--){
        int l=levelAt(pl,uint(o.x+x),uint(o.y+y));
        if(l!=0){
            uint v=uint(abs(l)),sgn=l<0?1u:0u,lead=1u,cap=i<low?(pl==0u?8u:5u):6u;
            if(i==0 && pl==0u){
                int balance=0;
                for(uint k=0u;k<cells;k++){
                    if(hasTop){uint w=a[EOB+cellIndex(uvec2(c.x+k,c.y-1u))]>>30;balance+=w==1u?1:w==2u?-1:0;}
                    if(hasLeft){uint w=a[EOB+cellIndex(uvec2(c.x-1u,c.y+k))]>>30;balance+=w==1u?1:w==2u?-1:0;}
                }
                putBool(C_DC_SIGN+2u*(balance==0?0u:balance<0?1u:2u),sgn);
                lead=0u;sgn=0u;
            }
            if(v>=cap)putRemainder(v-cap,average,sgn,lead);
            else putBits(lead,sgn);
        }
        x--;y++;
        if(x<0 || y>=n){d--;x=min(d,n-1);y=d-x;}
    }
    a[COUNTS+cid*4u+1u+pl]=tokenCount;
}
