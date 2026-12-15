// Apple Silicon, 8/10-bit planar 4:2:0. Sequential decode, bounded RAM.
#include <arm_neon.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/pixdesc.h>
}
using namespace std;

static void require(bool pass, const char *why) {
    if (!pass) { fprintf(stderr, "%s\n", why); exit(1); }
}

struct Plane {
    int w, h;
    vector<uint8_t> samples;
    explicit Plane(int w, int h) : w(w), h(h), samples(w*h) {}
    uint8_t at(int x, int y) const { return samples[y*w+x]; }
};

struct Picture {
    Plane y, uv;
    double t=0;
    Picture(int w, int h) : y(w,h), uv(w,h/2) {}
    // Downshift 10-bit like vf_vtinterp. Check identity separately at source precision.
    template<class T, int shift>
    void load(AVFrame *frame) {
        for (int r=0;r<y.h;r++) {
            auto p = (T*)(frame->data[0]+r*frame->linesize[0]);
            for (int x=0;x<y.w;x++) y.samples[r*y.w+x]=p[x]>>shift;
        }
        for (int r=0;r<uv.h;r++) {
            auto u = (T*)(frame->data[1]+r*frame->linesize[1]);
            auto v = (T*)(frame->data[2]+r*frame->linesize[2]);
            for (int x=0;x<uv.w/2;x++) {
                uv.samples[r*uv.w+2*x]=u[x]>>shift;
                uv.samples[r*uv.w+2*x+1]=v[x]>>shift;
            }
        }
    }
};

static bool identical(const AVFrame *a, const AVFrame *b, int bytes) {
    for (int i=0;i<3;i++) {
        int w=bytes*(a->width>>(i!=0)), h=a->height>>(i!=0);
        for (int r=0;r<h;r++)
            if (memcmp(a->data[i]+r*a->linesize[i],b->data[i]+r*b->linesize[i],w)) return false;
    }
    return true;
}

struct Stats {
    double y=0, uv=0, hist=0;
    Stats(const Picture& a,const Picture& b,int step) {
        int n=0, bins[32]={};
        for (int r=0;r<a.y.h;r+=step) for (int x=0;x<a.y.w;x+=step) {
            int p=a.y.at(x,r),q=b.y.at(x,r);
            bins[p>>3]++; bins[q>>3]--;
            y+=abs(p-q);
            uv+=abs(a.uv.at(x,r/2)-b.uv.at(x,r/2))+abs(a.uv.at(x+1,r/2)-b.uv.at(x+1,r/2));
            n++;
        }
        for (int h:bins) hist+=abs(h);
        y/=n; uv/=2*n; hist/=n;
    }
};

// Counts tiles touched in either plane. Attribute a tile to activity even if
// only one strong pixel differs. Matches the 16x16 Y / 16x8 UV hold check.
static int active(const Picture& a,const Picture& b) {
    int count=0;
    for(int y=0;y<a.y.h;y+=16) for(int x=0;x<a.y.w;x+=16) {
        for(int uv=0;uv<2;uv++){
            auto &p=uv?a.uv:a.y,&q=uv?b.uv:b.y;
            int rows=min(a.y.h-y,16)>>uv;
            auto off=(y>>uv)*p.w+min(x,p.w-16);
            uint8x16_t peak=vdupq_n_u8(0);
            uint16x8_t sum=vdupq_n_u16(0);
            for(int j=0;j<rows;j++,off+=p.w){
                auto d=vabdq_u8(vld1q_u8(p.samples.data()+off),vld1q_u8(q.samples.data()+off));
                peak=vmaxq_u8(d,peak);
                sum=vpadalq_u8(sum,d);
            }
            if(vmaxvq_u8(peak)>24 || vaddvq_u16(sum)>rows*32){count++;break;}
        }
    }
    return count;
}

// Translation hypothesis only. Report the winning offset, residual and
// independent validation on a disjoint grid; never bypass synthesis here.
static void pan(const Plane& a,const Plane& b,int &dx,int &dy,double &fit) {
    auto cost=[&](int u,int v,int start){
        int s=0;
        for(int y=start;y<a.h-24;y+=39) for(int x=start;x<a.w-24;x+=41)
            s+=min(40,abs(a.at(x,y)-b.at(x+u,y+v)));
        return s;
    };
    int best=cost(0,0,24);
    auto test=[&](int x,int y){
        int c=cost(x,y,24);
        if(c<best){best=c;dx=x;dy=y;}
    };
    for(int i=-16;i<=16;i+=2){test(i,0);test(0,i);}
    for(int j=-16;j<=16;j+=4)for(int i=-16;i<=16;i+=4)test(i,j);
    int u=dx,v=dy;
    for(int j=v-2;j<=v+2;j++) for(int i=u-2;i<=u+2;i++)test(i,j);
    fit=1.-double(cost(dx,dy,42)+1)/(cost(0,0,42)+1);
}

int main(int argc,char**argv) {
    require(argc==2, "usage: survey input > pairs.csv");
    AVFormatContext *fmt=nullptr;
    av_log_set_level(AV_LOG_ERROR);
    require(avformat_open_input(&fmt,argv[1],nullptr,nullptr)>=0 &&
            avformat_find_stream_info(fmt,nullptr)>=0, "demux error");
    const AVCodec *codec=nullptr;
    int stream=av_find_best_stream(fmt,AVMEDIA_TYPE_VIDEO,-1,-1,&codec,0);
    require(stream>=0, "no video");
    auto st=fmt->streams[stream];
    auto dc=avcodec_alloc_context3(codec);
    require(dc && avcodec_parameters_to_context(dc,st->codecpar)>=0, "decoder unavailable");
    dc->thread_count=4;
    dc->err_recognition=AV_EF_EXPLODE;
    require(avcodec_open2(dc,codec,nullptr)>=0, "codec error");
    int w=dc->width,h=dc->height;
    require(w>=128 && h>=96 && !(w%2 || h%2),"unsupported size");
    Picture a(w,h),b(w,h);
    AVPacket *pkt=av_packet_alloc();
    AVFrame *frame=av_frame_alloc(),*last=av_frame_alloc();
    int index=0,fmt0=-1;
    double start=0;
    puts("right,t,dt,exact,y,c,hist,rtY,rtC,tiles,dx,dy,fit");
    auto feed=[&](AVPacket *packet){
        require(avcodec_send_packet(dc,packet)>=0,"packet failure");
        int code;
        while((code=avcodec_receive_frame(dc,frame))>=0){
            if(!index) fmt0=frame->format;
            require(frame->width==w && frame->height==h && frame->format==fmt0 &&
                    frame->best_effort_timestamp!=AV_NOPTS_VALUE && !frame->decode_error_flags,"source change/error");
            bool wide=fmt0==AV_PIX_FMT_YUV420P10LE;
            if(wide) b.load<uint16_t,2>(frame);
            else if(fmt0==AV_PIX_FMT_YUV420P) b.load<uint8_t,0>(frame);
            else require(false, "only planar 8 or 10 bit YUV420 supported");
            b.t=frame->best_effort_timestamp*av_q2d(st->time_base);
            if(index){
                require(b.t>a.t,"non-monotonic timestamp");
                bool exact=identical(last,frame,wide?2:1);
                Stats off(a,b,max(2,(w/128)&~1)),rt(a,b,16);
                int changed=exact?0:active(a,b),dx=0,dy=0;
                double fit=0;
                if (changed>0 && off.y>0.7 && off.y<48)
                    pan(a.y,b.y,dx,dy,fit);
                printf("%d,%.7f,%.7f,%d,%.5f,%.5f,%.5f,%.5f,%.5f,%.7f,%d,%d,%.5f\n",
                       index,b.t-start,b.t-a.t,exact,off.y,off.uv,off.hist,rt.y,rt.uv,
                       double(changed)/(((w+15)/16)*((h+15)/16)),dx,dy,fit);
            } else start=b.t;
            index++;
            av_frame_unref(last);
            av_frame_move_ref(last,frame);
            swap(a,b);
        }
        require(code==AVERROR(EAGAIN) || code==AVERROR_EOF,"frame failure");
    };
    int err;
    while ((err=av_read_frame(fmt,pkt))>=0){
        if(pkt->stream_index==stream) feed(pkt);
        av_packet_unref(pkt);
    }
    require(err==AVERROR_EOF,"read failure");
    feed(nullptr);
    fprintf(stderr,"%dx%d %s n=%d span=%.3f container=%.3f\n",w,h,av_get_pix_fmt_name((AVPixelFormat)fmt0),
            index,a.t-start,fmt->duration/double(AV_TIME_BASE));
    require(index>1,"empty");
    av_frame_free(&frame); av_frame_free(&last);
    av_packet_free(&pkt); avcodec_free_context(&dc); avformat_close_input(&fmt);
}
