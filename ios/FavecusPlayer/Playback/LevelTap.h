#pragma once
#import <AVFoundation/AVFoundation.h>
#import <MediaToolbox/MediaToolbox.h>
#include <math.h>
#include <stdlib.h>

// AVPlayer.volume の上限を超える補正だけ、復号されたサンプルに適用する。
// 状態はタップ単位。レンダリング中はメモリ確保・ロック・Swiftへの呼び出しをしない。
typedef struct { float gain; bool supported; } FPLevel;

static void FPInit(MTAudioProcessingTapRef tap, void *info, void **storage) {
    *storage = info;
}
static void FPFinish(MTAudioProcessingTapRef tap) {
    free(MTAudioProcessingTapGetStorage(tap));
}
static void FPPrepare(MTAudioProcessingTapRef tap, CMItemCount frames, const AudioStreamBasicDescription *format) {
    FPLevel *state = MTAudioProcessingTapGetStorage(tap);
    state->supported = format->mFormatID == kAudioFormatLinearPCM &&
        (format->mFormatFlags & kAudioFormatFlagIsFloat) && format->mBitsPerChannel == 32;
}
static void FPProcess(MTAudioProcessingTapRef tap, CMItemCount requested, MTAudioProcessingTapFlags flags,
                      AudioBufferList *buffers, CMItemCount *actual, MTAudioProcessingTapFlags *outFlags) {
    if (MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, outFlags, NULL, actual) != noErr) {
        *actual = 0;
        return;
    }
    FPLevel *state = MTAudioProcessingTapGetStorage(tap);
    if (!state->supported || *actual <= 0) return;
    for (UInt32 i = 0; i < buffers->mNumberBuffers; ++i) {
        AudioBuffer b = buffers->mBuffers[i];
        float *samples = b.mData;
        size_t count = MIN(b.mDataByteSize / sizeof(float), (size_t)*actual * b.mNumberChannels);
        for (size_t j = 0; samples && j < count; ++j) {
            float x = samples[j] * state->gain;
            float excess = fabsf(x) - 0.85f;
            samples[j] = excess <= 0 ? x : copysignf(0.85f + 0.15f * tanhf(excess / 0.15f), x);
        }
    }
}
static inline void FPSetBoost(AVMutableAudioMixInputParameters *params, float gain) {
    FPLevel *state = calloc(1, sizeof(FPLevel));
    if (!state) return;
    state->gain = gain;
    MTAudioProcessingTapCallbacks callbacks = {
        kMTAudioProcessingTapCallbacksVersion_0, state, FPInit, FPFinish, FPPrepare, NULL, FPProcess
    };
    MTAudioProcessingTapRef tap = NULL;
    if (MTAudioProcessingTapCreate(NULL, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) != noErr) {
        free(state);
        return;
    }
    params.audioTapProcessor = tap;
    CFRelease(tap);
}
