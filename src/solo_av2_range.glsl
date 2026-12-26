// AV2 range coder: one workgroup per tile. Tokens are taken in batches of FEED.
// Each batch runs in three steps:
//  1. CDF adaptation. A lane owns the contexts that hash to it, so contexts
//     adapt in parallel; every token is replaced by its two probabilities.
//  2. Lane 0 alone follows the 16-bit range and the output position.
//  3. The numbers to add to "low" are now independent of each other. All lanes
//     add them into 16-bit digits and one pass resolves the carries.
const uint RN=STAGE==S_RANGE?1u:0u;
const uint FEED=128u,DIGITS=FEED*26u/16u+8u;
shared uint cdf[RN*CDF_WORDS+4u];                // two 16-bit slots per word
shared uint feed[RN*FEED+1u];                      // token, then probabilities
shared uint steps_[RN*FEED+1u];                    // range | position << 16
shared uint owned[RN*GX*FEED/32u+1u];              // tokens of each lane, one bit each
shared uint digit[RN*DIGITS+1u];                   // digit[0] receives the carry
shared uint cellStart[RN*64u+1u],cellPart[RN*128u+1u],rState[3];
// Minimum probabilities, (value + 1) / 8 in one nibble per symbol, by N.
const uint MIN_PROB[8]=uint[](0u,0x8u,0xb6u,0xc84u,0xda74u,0xeb863u,0xeca753u,0xeca8642u);

// Adapts the CDFs of one lane in token order. The current CDF stays in
// registers until a token of another context arrives. Each token becomes the
// scaled probabilities at both ends of its interval, 15 bits each; bit 30
// stands for the full range.
uvec4 kLo,kHi;
uint kAt=0u,kN=0u,kCount;
void storeContext(){
    if(kN==0u)return;
    uint w=kAt>>1;
    if(kN<4u)kLo[kN]=kCount;else kHi[kN-4u]=kCount;
    cdf[w]=kLo.x|(kLo.y<<16);
    if(kN>1u)cdf[w+1u]=kLo.z|(kLo.w<<16);
    if(kN>3u){cdf[w+2u]=kHi.x|(kHi.y<<16);cdf[w+3u]=kHi.z|(kHi.w<<16);}
}
uint adaptSymbol(uint token){
    uint at=token>>6,n=(token>>3)&7u,s=token&7u;
    if(at!=kAt || kN==0u){
        storeContext();
        kAt=at;kN=n;
        uint w=at>>1;
        uvec2 x=uvec2(cdf[w],cdf[w+1u]);
        kLo=uvec4(x.x&0xffffu,x.x>>16,x.y&0xffffu,x.y>>16);
        if(n>3u){x=uvec2(cdf[w+2u],cdf[w+3u]);kHi=uvec4(x.x&0xffffu,x.x>>16,x.y&0xffffu,x.y>>16);}
        kCount=n>3u?kHi[n-4u]:kLo[n];
    }
    uint count=kCount&63u,rate=((kCount>>(12u-(count>>4)*3u))&7u)+(n>2u?3u:2u);
    uint u=s==0u?0u:s<=4u?kLo[s-1u]:kHi[s-5u],v=s==n?0u:s<4u?kLo[s]:kHi[s-4u];
    if(count<32u)kCount++;
    uvec4 below=uvec4(lessThan(uvec4(0u,1u,2u,3u),uvec4(s)));
    kLo=kLo+((32768u*below-kLo*below)>>rate)-((kLo-kLo*below)>>rate);
    if(n>4u){
        below=uvec4(lessThan(uvec4(4u,5u,6u,7u),uvec4(s)));
        kHi=kHi+((32768u*below-kHi*below)>>rate)-((kHi-kHi*below)>>rate);
    }
    if(n==1u)return s!=0u?(((u>>7)<<7)+64u)<<15:(1u<<30)|(((v>>7)<<7)+64u);
    uint m=MIN_PROB[n];
    u=s==0u?1u<<30:uint(max(int(u|127u)+1-int(((m>>(4u*s-4u))&15u)*8u),0))<<15;
    v=s==n?0u:uint(max(int(v|127u)+1-int(((m>>(4u*s))&15u)*8u),0));
    return u|v;
}
uint scaleRange(uint r,uint pr){return (((r>>8)*pr)>>10)<<3;}

// Loads the token counts of one superblock and their running sums.
uint loadSuperblock(uint sb){
    uint lane=gl_LocalInvocationID.x,sum=0u;
    if(lane<64u){
        uint at=COUNTS+(sb*64u+lane)*4u,c0=a[at],c1=c0+a[at+1u],c2=c1+a[at+2u];
        sum=c2+a[at+3u];
        cellPart[2u*lane]=c0|(c1<<16);cellPart[2u*lane+1u]=c2;
        cellStart[lane]=sum;
    }
    barrier();
    for(uint k=1u;k<64u;k<<=1){
        uint add=(lane&k)!=0u && lane<64u?cellStart[(lane&~(2u*k-1u))+k-1u]:0u;
        barrier();
        if(add!=0u)cellStart[lane]+=add;
        barrier();
    }
    return cellStart[63];
}
uint fetchToken(uint sb,uint index){
    uint c=0u;
    for(uint k=32u;k!=0u;k>>=1)if(cellStart[c+k-1u]<=index)c+=k;
    if(c!=0u)index-=cellStart[c-1u];
    uint id=sb*64u+c,ends=cellPart[2u*c],c2=cellPart[2u*c+1u];
    if(index<(ends&0xffffu))return a[T_MODES+id*MODE_CAP+index];
    if(index<(ends>>16))return a[T_Y+id*Y_CAP+index-(ends&0xffffu)];
    if(index<c2)return a[T_U+id*C_CAP+index-(ends>>16)];
    return a[T_V+id*C_CAP+index-c2];
}
// Adds value << shift bits, the lowest bit at stream position "at".
void addDigits(uint at,uint lo,uint hi){
    uint h=(at>>4)+1u,s=15u-(at&15u);
    uint d0=lo<<s,d1=(s==0u?0u:lo>>(32u-s))|(hi<<s);
    if((d0&0xffffu)!=0u)atomicAdd(digit[h],d0&0xffffu);
    if((d0>>16)!=0u)atomicAdd(digit[h-1u],d0>>16);
    if((d1&0xffffu)!=0u)atomicAdd(digit[h-2u],d1&0xffffu);
    if((d1>>16)!=0u)atomicAdd(digit[h-3u],d1>>16);
}
void rangeCode(){
    uint lane=gl_LocalInvocationID.x,ti=gl_WorkGroupID.x;
    if(ti>=TILES)return;
    uint col=ti%TILE_COLS,row=ti/TILE_COLS;
    uint x0=tileColStart(col),x1=tileColStart(col+1u),y0=tileRowStart(row),y1=tileRowStart(row+1u);
    uint gen=p.frame&1u,mine=CDFS+(gen*TILES+ti)*CDF_WORDS;
    uint from=CDFS+((gen^1u)*TILES+a[CTRL+C_DONOR+(gen^1u)])*CDF_WORDS;
    int q=int(a[CTRL+C_QP]);
    bool carry=isInter();
    uint bank=TABLE_CDF+CDF_WORDS*((q>90?1u:0u)+(q>140?1u:0u)+(q>190?1u:0u));
    for(uint i=lane;i<CDF_WORDS;i+=GX){
        uint v=carry?a[from+i]:src[bank+i];
        // Bit 15 marks adaptation slots. Their count, in the low six bits,
        // decays when a table is carried into the next frame.
        if(carry){
            if((v&0x8000u)!=0u)v=(v&~63u)|(((v&63u)*3u)>>2);
            if((v>>31)!=0u)v=(v&~0x3f0000u)|(((((v>>16)&63u)*3u)>>2)<<16);
        }
        cdf[i]=v;
    }
    for(uint i=lane;i<DIGITS;i+=GX)digit[i]=0u;
    uint base=STREAM+(y0*SBW+(y1-y0)*x0)*64u*STREAM_CAP,word=0u;   // finished 32-bit words
    uint sbs=(y1-y0)*(x1-x0),k=0u,taken=0u,range=0x8000u,offset=0u;
    uint sb=y0*SBW+x0,count=loadSuperblock(sb);
    while(k<sbs){
        uint fill=0u;
        while(k<sbs && fill<FEED){
            uint take=min(count-taken,FEED-fill);
            for(uint i=fill+(lane+GX-fill%GX)%GX;i<fill+take;i+=GX)feed[i]=fetchToken(sb,taken+i-fill);
            fill+=take;taken+=take;
            if(taken==count){
                k++;taken=0u;
                barrier();
                if(k<sbs){sb=(y0+k/(x1-x0))*SBW+x0+k%(x1-x0);count=loadSuperblock(sb);}
            }
        }
        for(uint i=0u;i<FEED/32u;i++)owned[lane*(FEED/32u)+i]=0u;
        barrier();
        for(uint i=lane;i<fill;i+=GX){
            uint t=feed[i];
            if((t>>31)==0u)atomicOr(owned[(((t>>6)*0x9e3779b1u)>>16)%GX*(FEED/32u)+(i>>5)],1u<<(i&31u));
        }
        barrier();
        for(uint w=0u;w<FEED/32u;w++){
            uint m=owned[lane*(FEED/32u)+w];
            while(m!=0u){
                uint i=w*32u+uint(findLSB(m));
                m&=m-1u;
                feed[i]=adaptSymbol(feed[i]);
            }
        }
        storeContext();
        kN=0u;
        barrier();
        if(lane==0u){
            uint r=range,at=offset,next=feed[0];
            for(uint i=0u;i<fill;i++){
                uint t=next;
                next=feed[i+1u];
                steps_[i]=r|(at<<16);
                bool bypass=(t>>31)!=0u;
                uint h=r>>8,x=(t>>30)!=0u?r:((h*(t>>15))>>7)&~7u;
                x-=((h*(t&0x7fffu))>>7)&~7u;
                uint d=142u-(floatBitsToUint(float(x))>>23);
                r=bypass?r:x<<d;at+=bypass?(t>>26)&31u:d;
            }
            rState[0]=r;rState[1]=at;
        }
        barrier();
        range=rState[0];offset=rState[1];
        for(uint i=lane;i<fill;i+=GX){
            uint t=feed[i],s=steps_[i],r=s&0xffffu,at=s>>16;
            if((t>>31)!=0u){
                uint hi,lo;umulExtended(t&0x3ffffffu,r,hi,lo);
                addDigits(at+((t>>26)&31u)+14u,lo,hi);
            }else if((t>>30)==0u)addDigits(at+14u,r-scaleRange(r,t>>15),0u);
        }
        bool last=k==sbs;
        barrier();
        // The end marker rounds up to a set bit at "offset" followed by zeros.
        if(last && lane==0u)addDigits(offset+14u,16383u,0u);
        barrier();
        uint used=((offset+14u)>>4)+2u,whole=offset>>5;
        if(lane==0u){
            uint c=0u;
            for(uint i=used;i>0u;){i--;uint t=digit[i]+c;digit[i]=i==0u?0u:t&0xffffu;c=t>>16;if(i==0u)c=t;}
            for(uint i=word;c!=0u && i>0u;){i--;uint t=a[base+i]+c;c=t<c?1u:0u;a[base+i]=t;}
            if(last){
                uint h=(offset>>4)+1u,b=offset&15u;
                digit[h]=(digit[h]&~(0xffffu>>b))|(0x8000u>>b);
                digit[h+1u]=0u;
            }
        }
        barrier();
        if(last)whole++;
        for(uint i=lane;i<whole;i+=GX)a[base+word+i]=(digit[1u+2u*i]<<16)|digit[2u+2u*i];
        word+=whole;
        if(last)break;
        // Unfinished digits move to the front.
        uint keep0=0u;
        if(lane<used-2u*whole)keep0=digit[1u+2u*whole+lane];
        barrier();
        for(uint i=lane;i<used+2u;i+=GX)digit[i]=0u;
        barrier();
        if(lane<used-2u*whole)digit[1u+lane]=keep0;
        offset&=31u;
        barrier();
    }
    barrier();
    // Bytes leave in big-endian order.
    for(uint i=lane;i<word;i+=GX){
        uint v=a[base+i];
        a[base+i]=(v>>24)|((v>>8)&0xff00u)|((v<<8)&0xff0000u)|(v<<24);
    }
    if(lane==0u){
        uint bytes=(word-1u)*4u+((offset&31u)>>3)+1u;
        a[TILE_BYTES+ti]=bytes;
        a[TILE_BYTES+128u+ti]=bytes-1u;
    }
    for(uint i=lane;i<CDF_WORDS;i+=GX)a[mine+i]=cdf[i];
}
