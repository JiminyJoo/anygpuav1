// One serial arithmetic state per tile. The range is normalized to 15
// fractional bits. 'code' measures distance from the low end of the interval.
shared uint dcdf[STAGE==S_RANGE?CDF_WORDS:1u];
uint cursor,limit,window,available,range_,code,error_;
uint take(uint n){
    if(available<n){
        for(uint j=0u;j<2u;j++){
            uint v=cursor<limit?(src[IN_PICTURE+(cursor>>2)]>>(8u*(cursor&3u)))&255u:0u;
            window=(window<<8)|v;cursor++;
        }
        available+=16u;
    }
    available-=n;
    return (window>>available)&((1u<<n)-1u);
}
uint bypass(uint n){
    uint out_=0u;
    for(uint i=0u;i<n;i++){
        code=code*2u+take(1u);
        uint bit=uint(code>=range_);
        code-=bit*range_;out_=out_*2u+bit;
    }
    return out_;
}
const uint floors_[8]=uint[](0u,8u,0xb6u,0xc84u,0xda74u,0xeb863u,0xeca753u,0xeca8642u);
uint symbol(uint at,uint n){
    uint base=at>>1;
    uint pc=dcdf[base+(n>>1)]>>(16u*(n&1u)),count=pc&63u;
    uint rate=((pc>>(12u-(count>>4)*3u))&7u)+(n>2u?3u:2u);
    uint upper=range_,lower=0u,s=0u;
    for(uint i=0u;i<n;i++){
        uint idx=base+(i>>1),sh=(i&1u)*16u,w=dcdf[idx],f=(w>>sh)&65535u;
        if(i==s){
            uint cut=((floors_[n]>>(4u*i))&15u)*8u;
            uint prob=max((f|127u)+1u,cut)-cut;
            lower=((range_>>8)*prob>>10)<<3;
            if(code>=range_-lower){upper=lower;lower=0u;s++;}
        }
        f=i<s?f+((32768u-f)>>rate):f-(f>>rate);
        dcdf[idx]=bitfieldInsert(w,f,int(sh),16);
    }
    if(count<32u)dcdf[base+(n>>1)]+=1u<<(16u*(n&1u));
    code-=range_-upper;
    range_=upper-lower;
    uint d=15u-log2u(range_);
    code=(code<<d)|take(d);range_<<=d;
    return s;
}
uint flag(uint at){return symbol(at,1u);}
void requireBit(uint v,uint expected){if(v!=expected)error_|=1u;}
uint splitAt(uvec2 c,uint w,uint h,uvec4 t){
    return flag(C_PART_SPLIT+2u*(partitionContext(c,w,h,t)+4u*max(w,h)));
}
void directionAt(uvec2 c,uint w,uint h,uvec4 t,uint expected){
    uint kind=w==h?(w==3u?6u:w==2u?3u:0u):w>h?(w==3u?5u:2u):(h==3u?4u:1u);
    requireBit(flag(C_PART_DIR+2u*(partitionContext(c,w,h,t)+4u*kind)),expected);
}
uint readSize(uvec2 c,uvec4 t){
    for(uint l=3u;l>0u;l--){
        uvec2 o=(c>>l)<<l;
        uint h=1u<<(l-1u);
        if(c.x!=o.x || (c.y!=o.y && c.y!=o.y+h))continue;
        bool wide=o.x+h<CW,tall=o.y+h<CH,first=c.y==o.y;
        if(wide || !tall){
            if(first && tall){
                if(splitAt(c,l,l,t)==0u){
                    if(c.x+2u*h>CW || c.y+2u*h>CH)error_|=2u;
                    return l;
                }
                directionAt(c,l,l,t,0u);
            }
            bool lower=l<2u || c.y+h/2u<CH;
            if(wide && lower)requireBit(splitAt(c,l,l-1u,t),1u);
            if(wide && (lower || 2u*CH>2u*c.y+h/2u))directionAt(c,l,l-1u,t,1u);
        }else if(first){
            bool right=l<2u || c.x+h/2u<CW;
            if(right)requireBit(splitAt(c,l-1u,l,t),1u);
            if(right || 2u*CW>2u*c.x+h/2u)directionAt(c,l-1u,l,t,0u);
        }
    }
    requireBit(splitAt(c,0u,0u,t),0u);
    return 0u;
}
uint readIntra(uvec2 c,uint size,uvec4 t){
    uint n=1u<<size;
    uint l=c.x>t.x?blkY(blockAt(c+uvec2(-1,n-1u))):0u;
    uint u=c.y>t.y?blkY(blockAt(c+uvec2(n-1u,-1))):0u;
    uint idx=symbol(C_INTRA_Y_SET,3u);
    if(idx==0u){
        uint ctx=uint(l>=M_V)+uint(u>=M_V);
        idx=symbol(C_INTRA_Y_IDX0+8u*ctx,7u);
        if(idx==7u)idx+=symbol(C_INTRA_Y_IDX1+8u*ctx,5u);
    }else{requireBit(idx,1u);idx=13u+bypass(4u);}
    uint mode=idx;
    if(idx>=5u){
        mode=idx==directionIndex(false,l,u,n>1u)?M_V:M_H;
        requireBit(directionIndex(mode==M_H,l,u,n>1u),idx);
    }
    uint uv=symbol(C_INTRA_UV_MODE+(mode>=M_V?8u:0u),7u);
    if(mode>=M_V)uv=uv==0u?mode:uv-1u;
    if(size>1u || (uv>M_PAETH && uv!=mode))error_|=4u;
    return size|(mode<<4)|(uv<<8);
}
ivec2 readDiff(){
    uint k=flag(C_SHELL_SET)!=0u?8u+symbol(C_SHELL_UPPER,N_SHELL_UPPER):symbol(C_SHELL_LOWER,N_SHELL_LOWER);
    uint off=0u;
    if(k<2u)off=flag(C_SHELL_OFFSET_LOW+2u*k);
    else if(k==2u){
        off=flag(C_SHELL_OFFSET_CL2);
        if(off!=0u)off+=bypass(1u);
        if(off==2u)off+=bypass(1u);
    }else for(uint i=0u;i<k;i++)off|=flag(C_SHELL_OFFSET_HI+2u*i)<<i;
    uint shell=off+(k==0u?0u:1u<<k),pair=0u;
    if(shell==0u)return ivec2(0);
    if(shell>=2u)pair=flag(C_COL_COMPONENT);
    if(pair==1u && shell>=4u)pair+=flag(C_COL_COMPONENT+2u);
    if(pair==2u && shell>=6u){
        uint lim=(shell>>1)-1u,b=log2u(lim),m=(2u<<b)-lim,v=bypass(b);
        if(v>=m)v=v*2u+bypass(1u)-m;
        pair+=v;
    }
    ivec2 v=ivec2(pair,shell-pair);
    if(pair*2u!=shell && flag(C_COL_INDEX+2u*min(k,3u))!=0u)v=v.yx;
    if(v.y!=0 && bypass(1u)!=0u)v.y=-v.y;
    if(v.x!=0 && bypass(1u)!=0u)v.x=-v.x;
    return v;
}
uint readMode(uvec2 c,uint size,uvec4 t,out uint mv){
    uint n=1u<<size;
    mv=0u;
    if(!isInter())return readIntra(c,size,t);
    uvec2 nb=neighbours(c,n,t);
    uint intra=c==t.xy?0u:uint((nb.x&BLK_INTER)==0u)+uint((nb.y&BLK_INTER)==0u);
    if(flag(C_INTRA+2u*(intra==2u?3u:intra))==0u)return readIntra(c,size,t);
    uint skip=uint((nb.x&BLK_SKIP)!=0u)+uint((nb.y&BLK_SKIP)!=0u);
    uint b=size|BLK_INTER|(flag(C_SKIP_TXFM+2u*skip)*BLK_SKIP);
    if(twoRefs()){
        uint vote=uint(clamp(1+refVote(nb.x)+refVote(nb.y),0,2));
        if(flag(C_SINGLE_REF+2u*vote)==0u)b|=BLK_GOLD;
    }
    uint ref=b&(BLK_INTER|BLK_GOLD),top=0u,left=0u;
    if(c.y>t.y)top=matchMode(c-uvec2(0,1),ref)|matchMode(uvec2(c.x+n-1u,c.y-1u),ref);
    if(c.x>t.x)left=matchMode(c-uvec2(1,0),ref)|matchMode(uvec2(c.x-1u,c.y+n-1u),ref);
    uint ctx=(top&1u)+(left&1u)+((top|left)&2u),mode=symbol(C_INTER_MODE+4u*ctx,2u);
    a[PRED+cellIndex(c)]=mode;
    if(mode!=P_GLOBAL){
        if((b&BLK_GOLD)!=0u)error_|=8u;
        uint drl=0u;
        while(drl<MAX_DRL && flag(C_DRL_IDX+2u*(drl*5u+ctx))!=0u)drl++;
        candCount=0u;candSteps=0u;buildCandidates(c,n,t);
        ivec2 v=cand[drl];
        if(mode==P_NEW)v+=2*readDiff();
        mv=packMv(v);
    }
    if(size==3u && (b&BLK_SKIP)==0u)error_|=8u;
    return b;
}
