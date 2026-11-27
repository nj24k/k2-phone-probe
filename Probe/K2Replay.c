#define _POSIX_C_SOURCE 200809L
#include "K2Replay.h"
#include "ProbeCore.h"
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

static double now(void) {
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC,&t)) return -1;
    return (double)t.tv_sec+(double)t.tv_nsec/1e9;
}
static uint32_t le32(const unsigned char *p) {
    return (uint32_t)p[0]|(uint32_t)p[1]<<8|(uint32_t)p[2]<<16|(uint32_t)p[3]<<24;
}
static float real32(const unsigned char *p) {
    uint32_t b=le32(p); float f; memcpy(&f,&b,sizeof f); return f;
}
static int number(FILE *f,float *x) {
    unsigned char b[4];
    if(fread(b,1,4,f)!=4) return 0;
    *x=real32(b); return isfinite(*x);
}
static int budget(ReplayResult *r,double start) {
    ProbeMemory m=probeMemory();
    if(m.footprintBytes>r->peakFootprint)r->peakFootprint=m.footprintBytes;
    if(m.headroomBytes<r->minHeadroom)r->minHeadroom=m.headroomBytes;
#if defined(__APPLE__) && TARGET_OS_IOS && !TARGET_OS_SIMULATOR
    if(m.headroomBytes<384ULL*1048576) return 2;
#endif
    double t=now();
    return t<0 || t-start>15 ? 4:0;
}
typedef uint32_t u4 __attribute__((vector_size(16)));
typedef float f4 __attribute__((vector_size(16)));
static float vecdot(const unsigned char *p,const f4 *even,const f4 *odd) {
    const u4 shift={0,8,16,24};
    const u4 mask={15,15,15,15};
    const f4 zero={7.5f,7.5f,7.5f,7.5f};
    f4 a={0},b={0};
    for(unsigned k=0;k<16;k++) {
        uint32_t word=le32(p+4*k);
        u4 all={word,word,word,word};
        u4 q=all>>shift;
        a+=(__builtin_convertvector(q&mask,f4)-zero)*even[k];
        b+=(__builtin_convertvector((q>>4)&mask,f4)-zero)*odd[k];
    }
    f4 c=a+b;
    return (c[0]+c[1])+(c[2]+c[3]);
}
static int matvec(FILE *f,const float *x,unsigned cols,float *y,unsigned rows,ReplayResult *r,double t,int vector) {
    unsigned char groups[68*64];
    unsigned count=(cols+127)/128;
    f4 even[1024],odd[1024];
    if(vector) {
        double begin=now();
        for(unsigned i=0;i<cols/8;i++) {
            const float *a=x+8*i;
            even[i]=(f4){a[0],a[2],a[4],a[6]};
            odd[i]=(f4){a[1],a[3],a[5],a[7]};
        }
        double end=now();
        if(begin<0||end<begin) return 4;
        r->matvecSeconds+=end-begin;
    }
    for(unsigned i=0;i<rows;i++) {
        if((i&255)==0) {int s=budget(r,t); if(s)return s;}
        double readStart=now();
        size_t got=fread(groups,68,count,f);
        double mathStart=now();
        if(got!=count) return 1;
        if(readStart<0||mathStart<readStart) return 4;
        r->weightReadSeconds+=mathStart-readStart;
        float sum=0;
        for(unsigned g=0;g<count;g++) {
            const unsigned char *p=groups+68*g;
            float scale=real32(p);
            if(!isfinite(scale)||scale<0) return 3;
            unsigned n=cols-g*128; if(n>128)n=128;
            float dot=0;
            if(vector&&n==128) dot=vecdot(p+4,even+16*g,odd+16*g);
            else for(unsigned j=0;j<n;j++) {
                unsigned q=(p[4+j/2]>>(4*(j%2)))&15;
                dot+=((float)q-7.5f)*x[g*128+j];
            }
            sum+=dot*scale;
        }
        if(!isfinite(sum))return 3;
        y[i]=sum;
        double mathEnd=now();
        if(mathEnd<mathStart) return 4;
        r->matvecSeconds+=mathEnd-mathStart;
    }
    return 0;
}
static ReplayResult replay(const char *path,int vector) {
    ReplayResult r={.status=1};
    if(!path)return r;
    int fd=open(path,O_RDONLY|O_NONBLOCK|O_CLOEXEC);
    if(fd<0)return r;
    struct stat st;
    if(fstat(fd,&st)||!S_ISREG(st.st_mode)||st.st_size<20||st.st_size>224LL*1048576) {
        close(fd);r.status=3;return r;
    }
    FILE *f=fdopen(fd,"rb");
    if(!f){close(fd);return r;}
    float *mem=NULL;
    double start=now();
    unsigned char header[20];
    r.status=3;
    if(fread(header,1,sizeof header,f)!=sizeof header||memcmp(header,"K2Q4MLP1",8))goto done;
    unsigned h=le32(header+8), w=le32(header+12), n=le32(header+16);
    if(!h||h>8192||!w||w>8192||!n||n>9)goto done;
    uint64_t expertBytes=68ULL*(2ULL*w*((h+127)/128)+h*((w+127)/128));
    if(20+8ULL*h+n*(8+expertBytes)!=(uint64_t)st.st_size)goto done;
    r.hidden=h;r.width=w;r.experts=n;
    r.minHeadroom=probeMemory().headroomBytes;
    r.status=budget(&r,start); if(r.status)goto done;
    mem=calloc(3ULL*h+2ULL*w,sizeof(float));
    if(!mem){r.status=2;goto done;}
    float *x=mem,*sum=x+h,*out=sum+h,*g=out+h,*u=g+w;
    for(unsigned i=0;i<h;i++) if(!number(f,x+i)){r.status=3;goto done;}
    unsigned ids[9];
    for(unsigned k=0;k<n;k++){
        unsigned char p[4];float weight;
        if(fread(p,1,4,f)!=4||!number(f,&weight)||weight<=0||weight>4){r.status=3;goto done;}
        ids[k]=le32(p);
        if((k==0&&(ids[k]!=UINT32_MAX||weight!=1))||(k>0&&ids[k]>=384)){r.status=3;goto done;}
        for(unsigned j=0;j<k;j++) if(ids[j]==ids[k]){r.status=3;goto done;}
        if((r.status=matvec(f,x,h,g,w,&r,start,vector))||(r.status=matvec(f,x,h,u,w,&r,start,vector)))goto done;
        for(unsigned i=0;i<w;i++) g[i]=(g[i]/(1+expf(-g[i])))*u[i];
        if((r.status=matvec(f,g,w,out,h,&r,start,vector)))goto done;
        for(unsigned i=0;i<h;i++)sum[i]+=weight*out[i];
    }
    double delta=0,ref=0,dot=0,mag=0;
    for(unsigned i=0;i<h;i++){
        float v;
        if(!number(f,&v)||!isfinite(sum[i])){r.status=3;goto done;}
        double a=sum[i],b=v; delta+=(a-b)*(a-b);ref+=b*b;dot+=a*b;mag+=a*a;
    }
    r.relativeL2=sqrt(delta/fmax(ref,1e-30));
    r.cosine=ref==0&&mag==0?1:dot/fmax(sqrt(ref*mag),1e-30);
    r.bytes=(uint64_t)st.st_size;
    r.status=budget(&r,start);
done:
    if(start>=0){double t=now();if(t>=start)r.seconds=t-start;}
    free(mem);fclose(f);return r;
}

ReplayResult k2Replay(const char *path) { return replay(path,0); }
ReplayResult k2ReplayVector(const char *path) { return replay(path,1); }
