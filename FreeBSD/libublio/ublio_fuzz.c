/* model-based test: ublio over a RAM device, checked against a flat array */
#include <sys/uio.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ublio.h"
#define SEC 512
static unsigned char *dev,*model,*maybe,*alt; static size_t devsz;
static long nr,nw,br,bw; static int failr,failw,strict=1;
static ssize_t rd(void*p,void*b,size_t n,off_t o){(void)p;
 if(o<0||o%SEC||n%SEC){printf("UNALIGNED read %zu@%jd\n",n,(intmax_t)o);abort();}
 if(failr&&random()%failr==0){errno=EIO;return -1;}
 if((size_t)o>=devsz)return 0; if(o+n>devsz)n=devsz-o; memcpy(b,dev+o,n);nr++;br+=n;return n;}
static ssize_t wr(void*p,void*b,size_t n,off_t o){(void)p;
 if(o<0||((o%SEC||n%SEC)&&strict)){if(failr){errno=EINVAL;return -1;}printf("UNALIGNED write %zu@%jd\n",n,(intmax_t)o);abort();}
 if(failw&&random()%failw==0){errno=EIO;return -1;}
 if(o+n>devsz){printf("FAIL write past end %zu@%jd\n",n,(intmax_t)o);exit(1);} memcpy(dev+o,b,n);nw++;bw+=n;return n;}
static ssize_t v(void*p,struct iovec*i,int c,off_t o,int w){ssize_t t=0,r;
 for(int k=0;k<c;k++){r=(w?wr:rd)(p,i[k].iov_base,i[k].iov_len,o+t);if(r<0)return -1;t+=r;if((size_t)r<i[k].iov_len)break;}return t;}
static ssize_t rv(void*p,struct iovec*i,int c,off_t o){return v(p,i,c,o,0);}
static ssize_t wv(void*p,struct iovec*i,int c,off_t o){return v(p,i,c,o,1);}
static struct ublio_param P(size_t bs,int items,int grace,int sync){struct ublio_param u;memset(&u,0,sizeof u);
 u.up_pread=rd;u.up_preadv=rv;u.up_pwrite=wr;u.up_pwritev=wv;u.up_blocksize=bs;u.up_items=items;u.up_grace=grace;u.up_sync_io=sync;return u;}
static size_t gbs;static int gi,gg,gs;static void bad(const char*w,int seed,int op,size_t at){printf("FAIL %s seed=%d op=%d at=%zu bs=%zu items=%d grace=%d sync=%d\n",w,seed,op,at,gbs,gi,gg,gs);exit(1);}
int main(int c,char**a){
 if(c>1&&!strcmp(a[1],"seq")){ size_t bs=atol(a[2]),ch=65536; devsz=256<<20;dev=calloc(1,devsz);
  struct ublio_param u=P(bs,64,32,0);ublio_filehandle_t h=ublio_open(&u);char*b=malloc(ch);
  for(size_t o=0;o<devsz;o+=ch){memset(b,o>>16,ch);if(ublio_pwrite(h,b,ch,o)!=(ssize_t)ch)abort();}
  ublio_close(h);printf("bs=%7zu: reads %5ld (%3ld MB)  writes %5ld (%3ld MB)\n",bs,nr,br>>20,nw,bw>>20);return 0;}
 int seeds=atoi(a[1]),base=c>2?atoi(a[2]):0,faults=c>3?atoi(a[3]):0,even=c>4?atoi(a[4]):0; long ops=0;
 for(int seed=base;seed<base+seeds;seed++){ srandom(seed); failr=failw=0;
  size_t bs=SEC<<(random()%5); int items=random()%12,grace=random()%8,sync=random()%4==0;
  gbs=bs;gi=items;gg=grace;gs=sync;
  devsz=bs*(8+random()%56)+(even?0:random()%(bs/SEC)*SEC);dev=malloc(devsz);model=malloc(devsz);maybe=calloc(1,devsz);
  for(size_t i=0;i<devsz;i++)model[i]=dev[i]=random();
  struct ublio_param u=P(bs,items,grace,sync);ublio_filehandle_t h=ublio_open(&u);if(!h)abort();
  unsigned char*b=malloc(devsz+2*bs);size_t seqo=0;
  for(int op=0;op<400;op++,ops++){ if(faults){failr=random()%2?20:0;failw=random()%2?20:0;}
   size_t gran=random()%2?SEC:1,o,n;int k=random()%10;
   n=1+random()%(random()%4?bs:4*bs); o=random()%devsz; if(k<4){o=seqo;if(random()%3==0){long j=random()%7-3;if((long)o+j>=0)o+=j;}else if(random()%4==0&&o>=n)o-=n;} 
   o-=o%gran;n+=gran-1;n-=n%gran; if(o>=devsz)o=0; if(o+n>devsz||(!even&&random()%16==0)){n=devsz-o;}
   size_t over=!even&&k>=7&&o+n==devsz?random()%(2*bs):0; if(!n)continue;
   if(k==9){ublio_fsync(h);continue;}
   if(k<7){for(size_t i=0;i<n;i++)b[i]=random(); ssize_t r=ublio_pwrite(h,b,n,o);
    if(r==(ssize_t)n){memcpy(model+o,b,n);memset(maybe+o,0,n);} else if(faults)memset(maybe+o,1,n); else bad("short write",seed,op,o);
    seqo=o+n;}
   else{ssize_t r=ublio_pread(h,b,n+over,o); if(r!=(ssize_t)n){if(!faults)bad("short read",seed,op,o);continue;}
    for(size_t i=0;i<n;i++)if(b[i]!=model[o+i]&&!maybe[o+i])bad("read mismatch",seed,op,o+i);}
  }
  failr=failw=0; if(ublio_fsync(h)<0)bad("fsync",seed,-1,0);
  for(size_t i=0;i<devsz;i++)if(dev[i]!=model[i]&&!maybe[i])bad("device mismatch",seed,-1,i);
  ublio_close(h);free(dev);free(model);free(maybe);free(b);}
 printf("ok: %d seeds, %ld ops\n",seeds,ops);return 0;}
