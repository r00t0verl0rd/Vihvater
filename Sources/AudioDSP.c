#include "AudioDSP.h"
#include <MediaToolbox/MediaToolbox.h>
#include <AudioToolbox/AudioToolbox.h>
#include <CoreMedia/CoreMedia.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

static inline float saturated(float x) {
    return isfinite(x) ? fmaxf(-1.0f,fminf(1.0f,x)) : 0.0f;
}
void VihvaterPCMApplyGain(float *samples,size_t count,float gain) {
    if (gain == 1.0f) return;
    if (gain == 0.0f) { memset(samples,0,count*sizeof(float)); return; }
    for (size_t i=0;i<count;i++) samples[i]=saturated(samples[i]*gain);
}

float VihvaterPCMPeak(const float *samples,size_t count) {
    float peak=0.0f;
    for(size_t i=0;i<count;i++) {
        float v=fabsf(samples[i]);
        if(isfinite(v)) peak=fmaxf(peak,v);
    }
    return peak;
}
typedef struct { _Atomic(float) peak; } PeakMailbox;
void *VihvaterPeakCreate(void) {
    PeakMailbox *m=malloc(sizeof(*m));
    if(m) atomic_init(&m->peak,-1.0f);
    return m;
}
void VihvaterPeakDestroy(void *meter) { free(meter); }
void VihvaterPeakPush(void *meter,float peak) {
    if(!meter || !isfinite(peak) || peak<0) return;
    PeakMailbox *m=meter;
    float previous=atomic_load_explicit(&m->peak,memory_order_relaxed);
    while(previous<peak && !atomic_compare_exchange_weak_explicit(&m->peak,&previous,peak,memory_order_relaxed,memory_order_relaxed)) {}
}
float VihvaterPeakTake(void *meter) {
    if(!meter) return -1.0f;
    return atomic_exchange_explicit(&((PeakMailbox*)meter)->peak,-1.0f,memory_order_relaxed);
}

typedef struct {
    double start,end;
    _Atomic(float) gain;
} GainSegment;
typedef struct {
    size_t count;
    AudioStreamBasicDescription format;
    atomic_int failed;
    double nextTime;
    int hasNextTime;
    GainSegment segments[];
} GainState;

static GainState *state(MTAudioProcessingTapRef tap) {
    return (GainState *)MTAudioProcessingTapGetStorage(tap);
}
static void tapInit(MTAudioProcessingTapRef tap,void *info,void **out) {
    (void)tap;
    *out=info;
}
static void tapFinalize(MTAudioProcessingTapRef tap) { free(state(tap)); }
static void tapPrepare(MTAudioProcessingTapRef tap,CMItemCount maxFrames,const AudioStreamBasicDescription *format) {
    (void)maxFrames;
    GainState *s=state(tap);
    s->format=*format;
    s->hasNextTime=0;
    atomic_store_explicit(&s->failed,0,memory_order_relaxed);
}
static void tapUnprepare(MTAudioProcessingTapRef tap) { state(tap)->hasNextTime=0; }
static int supported(const AudioStreamBasicDescription *f) {
    if (f->mFormatID != kAudioFormatLinearPCM ||
        (f->mFormatFlags & kAudioFormatFlagIsBigEndian) ||
        !f->mChannelsPerFrame || !isfinite(f->mSampleRate) || f->mSampleRate<=0) return 0;
    UInt32 channels=(f->mFormatFlags & kAudioFormatFlagIsNonInterleaved)?1:f->mChannelsPerFrame;
    // Some realtime Float32 formats omit the packed flag. Verify actual
    // frame layout rather than rejecting them solely on that flag.
    if(f->mBytesPerFrame != channels*(f->mBitsPerChannel/8)) return 0;
    if (f->mFormatFlags & kAudioFormatFlagIsFloat)
        return f->mBitsPerChannel==32 || f->mBitsPerChannel==64;
    return (f->mFormatFlags & kAudioFormatFlagIsSignedInteger) &&
           (f->mBitsPerChannel==16 || f->mBitsPerChannel==32);
}
static void processBuffer(AudioBuffer *b,const AudioStreamBasicDescription *f,size_t first,size_t count,float gain) {
    if (!b->mData || !b->mNumberChannels) return;
    size_t channels=b->mNumberChannels;
    size_t bytes=f->mBitsPerChannel/8;
    size_t begin=first*channels,end=(first+count)*channels;
    size_t capacity=b->mDataByteSize/bytes;
    if (begin>=capacity) return;
    if (end>capacity) end=capacity;
    if (gain==1.0f) return;
    if (gain==0.0f) { memset((uint8_t*)b->mData+begin*bytes,0,(end-begin)*bytes); return; }
    if (f->mFormatFlags & kAudioFormatFlagIsFloat) {
        if (bytes==4) VihvaterPCMApplyGain((float*)b->mData+begin,end-begin,gain);
        else {
            double *v=(double*)b->mData;
            for(size_t i=begin;i<end;i++) {
                double x=v[i]*gain;
                v[i]=isfinite(x)?fmax(-1,fmin(1,x)):0;
            }
        }
    } else if(bytes==2) {
        int16_t *v=(int16_t*)b->mData;
        for(size_t i=begin;i<end;i++) v[i]=(int16_t)fmaxf(-32768,fminf(32767,(float)v[i]*gain));
    } else {
        int32_t *v=(int32_t*)b->mData;
        for(size_t i=begin;i<end;i++) v[i]=(int32_t)fmax(-2147483648.0,fmin(2147483647.0,(double)v[i]*gain));
    }
}
static void silence(AudioBufferList *buffers) {
    for(UInt32 i=0;i<buffers->mNumberBuffers;i++)
        if(buffers->mBuffers[i].mData) memset(buffers->mBuffers[i].mData,0,buffers->mBuffers[i].mDataByteSize);
}
static void tapProcess(MTAudioProcessingTapRef tap,CMItemCount requested,
                       MTAudioProcessingTapFlags flags,AudioBufferList *buffers,
                       CMItemCount *frames,MTAudioProcessingTapFlags *outFlags) {
    GainState *s=state(tap);
    if(flags & kMTAudioProcessingTapFlag_StartOfStream) s->hasNextTime=0;
    CMTimeRange range=kCMTimeRangeInvalid;
    OSStatus status=MTAudioProcessingTapGetSourceAudio(tap,requested,buffers,outFlags,&range,frames);
    if(status!=noErr) {
        // A seek/teardown may interrupt GetSourceAudio. Do not permanently
        // poison the next playback on a transient pull failure.
        if(!(flags & kMTAudioProcessingTapFlag_StartOfStream)) atomic_store_explicit(&s->failed,1,memory_order_relaxed);
        *frames=0; return;
    }
    if(*frames<=0) return;
    if(!supported(&s->format)) {
        atomic_store_explicit(&s->failed,1,memory_order_relaxed); silence(buffers); return;
    }
    double start=CMTimeGetSeconds(range.start),duration=CMTimeGetSeconds(range.duration);
    double step=duration/(double)*frames;
    if(!isfinite(step) || step<=0) step=1.0/s->format.mSampleRate;
    if(!isfinite(start)) {
        if(s->hasNextTime) start=s->nextTime;
        else if(s->count==1) start=s->segments[0].start;
        else { silence(buffers); return; }
    }
    s->nextTime=start+step*(double)*frames;
    s->hasNextTime=1;
    // Time ranges supplied by the tap are in composition time. Select the
    // segment at each boundary, including buffers spanning two edited clips.
    size_t lo=0,hi=s->count;
    while(lo<hi) {
        size_t mid=lo+(hi-lo)/2;
        if(s->segments[mid].end<=start+1e-8) lo=mid+1; else hi=mid;
    }
    size_t index=lo,frame=0,n=(size_t)*frames;
    while(frame<n) {
        double time=start+(double)frame*step;
        while(index<s->count && s->segments[index].end<=time+1e-8) index++;
        float gain=0;
        double boundary=INFINITY;
        if(index<s->count) {
            GainSegment *segment=&s->segments[index];
            if(time+1e-8>=segment->start) {
                gain=atomic_load_explicit(&segment->gain,memory_order_relaxed);
                boundary=segment->end;
            } else boundary=segment->start;
        }
        size_t next=n;
        if(isfinite(boundary)) {
            double at=ceil((boundary-start)/step-1e-7);
            if(at<(double)n) next=at>(double)frame?(size_t)at:frame+1;
        }
        for(UInt32 i=0;i<buffers->mNumberBuffers;i++)
            processBuffer(&buffers->mBuffers[i],&s->format,frame,next-frame,gain);
        frame=next;
    }
}
void *VihvaterGainTapCreate(const double *starts,const double *ends,const float *gains,size_t count) {
    if(!count || count>2000) return NULL;
    GainState *s=calloc(1,sizeof(GainState)+count*sizeof(GainSegment));
    if(!s) return NULL;
    s->count=count;
    atomic_init(&s->failed,0);
    for(size_t i=0;i<count;i++) {
        s->segments[i].start=starts[i]; s->segments[i].end=ends[i];
        atomic_init(&s->segments[i].gain,gains[i]);
    }
    MTAudioProcessingTapCallbacks callbacks={
        .version=kMTAudioProcessingTapCallbacksVersion_0,
        .clientInfo=s,.init=tapInit,.finalize=tapFinalize,.prepare=tapPrepare,
        .unprepare=tapUnprepare,.process=tapProcess
    };
    MTAudioProcessingTapRef tap=NULL;
    OSStatus status=MTAudioProcessingTapCreate(kCFAllocatorDefault,&callbacks,
                                            kMTAudioProcessingTapCreationFlag_PreEffects,&tap);
    if(status!=noErr || !tap) { if(tap) CFRelease(tap); else free(s); return NULL; }
    return (void*)tap;
}
void VihvaterGainTapSet(void *tap,size_t index,float gain) {
    GainState *s=state((MTAudioProcessingTapRef)tap);
    if(index<s->count) atomic_store_explicit(&s->segments[index].gain,gain,memory_order_relaxed);
}
int VihvaterGainTapFailed(void *tap) {
    return atomic_load_explicit(&state((MTAudioProcessingTapRef)tap)->failed,memory_order_relaxed);
}
