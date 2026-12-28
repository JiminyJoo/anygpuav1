// In-loop filters. Both read one picture buffer and write another, so every
// invocation is independent of the others.

// --- deblocking -------------------------------------------------------------
// The samples across one edge segment: 8 before and 8 after, 4 lines.
const int DB_Q_FIRST[3]=int[](45,40,32);
const int DB_Q_MULT[8]=int[](32,25,19,19,0,18,0,17);
const int DB_W_MULT[8]=int[](85,51,37,28,0,20,0,15);
// Transpose vertical reads once. Shared rows are banked by lane so
// variable filter lengths do not spill a private 64-element array.
shared uint edgePx[STAGE==S_DEBLOCK?16u*GX:1u];
int across(int d,int line){
    return int(edgePx[uint(d+8)*GX+gl_LocalInvocationID.x]>>(8*line))&255;
}
int curve(int d,int line){return abs(across(d-1,line)-2*across(d,line)+across(d+1,line));}
// Deviation from a straight line over n samples on either side.
int ramp(int n,int side,int line){
    return side<0?abs(across(-1,line)-across(-n-1,line)-n*(across(-1,line)-across(-2,line)))
                 :abs(across(0,line)-across(n,line)-n*(across(0,line)-across(1,line)));
}
int rampMean(int n,int side){return (ramp(n,side,0)+ramp(n,side,3)+1)>>1;}
int filterWidth(int neg,int pos,int q,int side){
    int second[4];
    for(int d=-2;d<2;d++)second[d+2]=(curve(d,0)+curve(d,3)+1)>>1;
    int high=max(second[0],second[3]),transition=second[1]+second[2];
    if(high>side)return 0;
    if(pos==1 || high>(side>>2) || transition>q*4)return 1;
    if(high>(side>>3) || transition>q*3)return 2;
    int end=(side*3)>>4;
    if(neg>=3 && rampMean(3,-1)>end)return 2;
    if(rampMean(3,1)>end)return 2;
    if(pos==3)return 3;
    transition<<=4;
    int last=3;
    for(int d=4;d<=pos;d+=2){
        int n=min(7,d);
        end=(side*d)>>4;
        if(transition>q*DB_Q_FIRST[(d-4)>>1])return last;
        if(neg>=n && rampMean(n,-1)>end)return last;
        if(rampMean(n,1)>end)return last;
        last=d;
    }
    return pos;
}
// Filters across one edge at "edge" and applies the result to the four tile
// samples that start "first" samples after it.
void filterEdge(uint f,uint pl,bool vertical,ivec2 edge,int first,int neg,int pos,inout int t[16]){
    int reach=pos>3?8:4;
    for(int k=-reach;k<reach;k+=vertical?4:1){
        ivec2 o=edge+(vertical?ivec2(k,0):ivec2(0,k));
        if(vertical){
            uvec4 rows;
            for(int l=0;l<4;l++)rows[l]=a[pixelWord(f,pl,uint(o.x),uint(o.y+l))];
            for(int i=0;i<4;i++){
                uvec4 r=(rows>>(8*i))&255u;
                edgePx[uint(k+8+i)*GX+gl_LocalInvocationID.x]=r.x|(r.y<<8)|(r.z<<16)|(r.w<<24);
            }
        }else edgePx[uint(k+8)*GX+gl_LocalInvocationID.x]=a[pixelWord(f,pl,uint(o.x),uint(o.y))];
    }
    int q=int(a[CTRL+C_QTHR]),width=filterWidth(neg,pos,q,int(a[CTRL+C_SIDE]));
    if(width<1)return;
    int limit=q*DB_Q_MULT[width-1],mine=first<0?min(width,neg):width;
    for(int l=0;l<4;l++){
        int d=clamp(4*(3*(across(0,l)-across(-1,l))-(across(1,l)-across(-2,l))),-limit,limit)*DB_W_MULT[mine-1];
        for(int i=0;i<4;i++){
            int at=first+i,j=at<0?-1-at:at;
            if(j>=mine)continue;
            int c=(d*(mine-j)+1024)>>11;
            t[i*4+l]=clamp(t[i*4+l]+(at<0?c:-c),0,255);
        }
    }
}
uint planeCells(uint pl){return pl==0u?8u:4u;}
int widthLimit(uint pl,uint sa,uint sb){
    // Transform sizes on both sides, as log2(cells).
    uint s=min(sa,sb);
    return pl==0u?(s==0u?3:s==1u?6:8):s==0u?1:s==1u?3:4;
}
// Wave 0 filters vertical edges, wave 1 horizontal ones. One 4x4 tile each.
void deblock(){
    uint id=gl_GlobalInvocationID.x+gl_WorkGroupID.y*gl_NumWorkGroups.x*GX;
    uint lumaTiles=PW*PH/16u,pl=0u,at=id;
    if(id>=lumaTiles*3u/2u)return;
    if(id>=lumaTiles){pl=1u+(id-lumaTiles)/(lumaTiles/4u);at=(id-lumaTiles)%(lumaTiles/4u);}
    uint ts=planeStride(pl)/4u,unit=planeCells(pl);
    ivec2 o=ivec2(at%ts,at/ts)*4;
    bool vertical=p.wave==0u;
    uvec2 c=uvec2(o)/unit;
    if(c.x>=CW || c.y>=CH)return;
    uint from=vertical?F_REC:F_TMP,to=vertical?F_TMP:USE_CDEF?F_REC:curFrame();
    uint words[4];
    int t[16];
    for(uint l=0u;l<4u;l++)words[l]=a[pixelWord(from,pl,uint(o.x),uint(o.y)+l)];
    uint s=blkSize(blockAt(c)),n=unit<<s;
    uvec2 origin=((c>>s)<<s)*unit;
    int start=vertical?int(origin.x):int(origin.y),here=vertical?o.x:o.y,along=vertical?o.y:o.x;
    int before=here-start,after=start+int(n)-here;
    if(before>=8 && after>8){                      // out of reach of any edge
        for(uint l=0u;l<4u;l++)a[pixelWord(to,pl,uint(o.x),uint(o.y)+l)]=words[l];
        return;
    }
    for(uint l=0u;l<4u;l++)for(uint i=0u;i<4u;i++)
        t[vertical?i*4u+l:l*4u+i]=int(words[l]>>(8u*i))&255;
    int end=int(vertical?CW:CH)*int(unit),sb=int(unit)*8;
    for(int side=0;side<2;side++){
        if(side==0?(start==0 || before>=8):(start+int(n)>=end || after>8))continue;
        int e=side==0?start:start+int(n);
        // The block on the other side of this edge, next to this tile.
        uvec2 oc=vertical?uvec2(side==0?c.x-(uint(before)/unit)-1u:uint(e)/unit,c.y)
                         :uvec2(c.x,side==0?c.y-(uint(before)/unit)-1u:uint(e)/unit);
        int pos=widthLimit(pl,s,blkSize(blockAt(oc)));
        // Shorter filters above superblock rows and left of tile boundaries.
        bool tight=(e%sb)==0;
        if(vertical && tight){
            tight=false;
            for(uint k=1u;k<TILE_COLS;k++)tight=tight || int(tileColStart(k))*sb==e;
        }
        int neg=tight?min(pl==0u?6:2,pos):pos;
        if(side==0?before>=pos:after>neg+3)continue;
        filterEdge(from,pl,vertical,vertical?ivec2(e,along):ivec2(along,e),here-e,neg,pos,t);
    }
    for(uint l=0u;l<4u;l++){
        uint w=0u;
        for(uint i=0u;i<4u;i++)w|=uint(t[vertical?i*4u+l:l*4u+i])<<(8u*i);
        a[pixelWord(to,pl,uint(o.x),uint(o.y)+l)]=w;
    }
}

// --- CDEF -------------------------------------------------------------------
// One superblock per workgroup. Shared words hold the superblock with a margin
// of four pixels (luma 72x68, chroma 40x36).
const uint CD=STAGE==S_CDEF && USE_CDEF?1u:0u;
shared uint dPix[CD*1944u+1u],dDir[CD*64u+1u];     // direction | luma strength << 8 | filter << 31
uint cdefBase(uint pl){return pl==0u?0u:1224u+(pl-1u)*360u;}
int cdefPixel(uint pl,ivec2 v){                    // relative to the superblock
    int row=pl==0u?72:40;
    int i=(v.y+2)*row+v.x+4;
    return int(dPix[cdefBase(pl)+uint(i>>2)]>>(8*(i&3)))&255;
}
int constrainDiff(int d,int threshold,int shift){
    int m=abs(d);
    m=min(m,max(0,threshold-(m>>shift)));
    return d<0?-m:m;
}
uint cdefDirection(uvec2 c,out uint variance){
    int hv[16],diag[30],alt[44];
    for(int i=0;i<16;i++)hv[i]=0;
    for(int i=0;i<30;i++)diag[i]=0;
    for(int i=0;i<44;i++)alt[i]=0;
    for(int y=0;y<8;y++)for(int x=0;x<8;x++){
        int v=cdefPixel(0u,ivec2(c)*8+ivec2(x,y))-128;
        diag[y+x]+=v;diag[15+7+y-x]+=v;
        hv[y]+=v;hv[8+x]+=v;
        alt[y+(x>>1)]+=v;alt[11+3+y-(x>>1)]+=v;alt[22+3-(y>>1)+x]+=v;alt[33+(y>>1)+x]+=v;
    }
    int cost[8]=int[](0,0,0,0,0,0,0,0);
    for(int n=0;n<8;n++){cost[2]+=hv[n]*hv[n];cost[6]+=hv[8+n]*hv[8+n];}
    cost[2]*=105;cost[6]*=105;
    for(int n=0;n<7;n++){
        int d=840/(n+1);
        cost[0]+=(diag[n]*diag[n]+diag[14-n]*diag[14-n])*d;
        cost[4]+=(diag[15+n]*diag[15+n]+diag[29-n]*diag[29-n])*d;
    }
    cost[0]+=diag[7]*diag[7]*105;cost[4]+=diag[22]*diag[22]*105;
    for(int n=0;n<4;n++){
        int o=11*n,sum=0;
        for(int m=0;m<5;m++)sum+=alt[o+3+m]*alt[o+3+m];
        sum*=105;
        for(int m=0;m<3;m++)sum+=(alt[o+m]*alt[o+m]+alt[o+10-m]*alt[o+10-m])*(840/(2*m+2));
        cost[2*n+1]=sum;
    }
    uint best=0u;
    for(uint n=1u;n<8u;n++)if(uint(cost[n])>uint(cost[best]))best=n;
    variance=(uint(cost[best])-uint(cost[best^4u]))>>10;
    return best;
}
void cdef(){
    uint lane=gl_LocalInvocationID.x;
    if(!USE_CDEF){                                 // unfiltered copy
        uint base=(gl_WorkGroupID.y*gl_NumWorkGroups.x+gl_WorkGroupID.x)*1536u;
        for(uint i=lane;i<1536u;i+=GX)a[FRAMES+curFrame()*FRAME_WORDS+base+i]=a[FRAMES+F_REC*FRAME_WORDS+base+i];
        return;
    }
    uvec2 cell=gl_WorkGroupID.xy*8u;
    if(cell.x>=CW || cell.y>=CH)return;
    for(uint i=lane;i<1944u;i+=GX){
        uint pl=i<1224u?0u:i<1584u?1u:2u,r=i-cdefBase(pl),row=pl==0u?18u:10u;
        ivec2 at=ivec2(cell*planeCells(pl))+ivec2(int(r%row)*4-4,int(r/row)-2);
        ivec2 size=ivec2(planeStride(pl),pl==0u?PH:PH/2u);
        at.y=clamp(at.y,0,size.y-1);at.x=clamp(at.x,0,size.x-4);
        dPix[i]=a[pixelWord(F_REC,pl,uint(at.x),uint(at.y))];
    }
    barrier();
    uint ys=a[CTRL+C_CDEF_Y],us=a[CTRL+C_CDEF_UV];
    int damping=int(a[CTRL+C_CDEF_DAMP]);
    {
        uvec2 c=uvec2(lane&7u,lane>>3),g=cell+c;
        dDir[lane]=0u;
        if(g.x<CW && g.y<CH && (ys|us)!=0u && (blockAt(g)&BLK_SKIP)==0u){
            uint variance=0u,dir=0u,pri=ys>>2;
            if((ys>>2)!=0u || (us>>2)!=0u)dir=cdefDirection(c,variance);
            if(pri!=0u){
                uint i=(variance>>6)!=0u?min(log2u(variance>>6),12u):0u;
                pri=variance==0u?0u:(pri*(4u+i)+8u)>>4;
            }
            dDir[lane]=dir|(pri<<8)|0x80000000u;
        }
    }
    barrier();
    ivec2 limit=ivec2(CW,CH);
    for(uint t=lane;t<1536u;t+=GX){
        uint pl=t<1024u?0u:t<1280u?1u:2u,r=t-(pl==0u?0u:768u+256u*pl),row=pl==0u?16u:8u,unit=planeCells(pl);
        ivec2 at=ivec2(r%row*4u,r/row);
        uvec2 c=uvec2(at)/unit,g=cell+c;
        if(g.x>=CW || g.y>=CH)continue;
        uint d=dDir[c.y*8u+c.x];
        int i0=(at.y+2)*(pl==0u?72:40)+at.x+4;
        uint word=dPix[cdefBase(pl)+uint(i0>>2)];
        int pri=pl==0u?int((d>>8)&63u):int(us>>2),sec=int((pl==0u?ys:us)&3u);
        sec+=sec==3?1:0;
        if((d>>31)!=0u && (pri|sec)!=0){
            // Without a primary strength the secondary taps use direction 0.
            int dir=(pl==0u?ys>>2:us>>2)!=0u?int(d&7u):0;
            int priShift=pri!=0?max(0,damping-(pl==0u?0:1)-findMSB(pri)):0,secShift=sec!=0?max(0,damping-(pl==0u?0:1)-findMSB(sec)):0;
            ivec2 lo=-ivec2(cell*unit),hi=limit*int(unit)+lo;
            uint filtered=0u;
            for(int x=0;x<4;x++){
                ivec2 me=at+ivec2(x,0);
                int px=int(word>>(8*x))&255,sum=0,mn=px,mx=px,tapP=4-(pri&1);
                for(int k=0;k<2;k++){
                    for(int j=0;j<3;j++){
                        if(j==0?pri==0:sec==0)continue;
                        int off=CDEF_DIR[(dir+(j==0?2:j==1?4:0))*2+k],dy=(off+26)/12-2;
                        ivec2 v=ivec2(off-12*dy,dy);
                        for(int s=0;s<2;s++){
                            ivec2 q=me+(s==0?v:-v);
                            if(any(lessThan(q,lo)) || any(greaterThanEqual(q,hi)))continue;
                            int o=cdefPixel(pl,q);
                            sum+=j==0?tapP*constrainDiff(o-px,pri,priShift):(2-k)*constrainDiff(o-px,sec,secShift);
                            mn=min(mn,o);mx=max(mx,o);
                        }
                    }
                    tapP=(tapP&3)|2;
                }
                int v=px+((sum-(sum<0?1:0)+8)>>4);
                if(pri!=0 && sec!=0)v=clamp(v,mn,mx);
                filtered|=uint(v&255)<<(8*x);
            }
            word=filtered;
        }
        uvec2 o=cell*unit+uvec2(at);
        a[pixelWord(curFrame(),pl,o.x,o.y)]=word;
    }
}
