#pragma once

#include <cstdint>

namespace oboe {

enum class DataCallbackResult : int32_t {
    Continue = 0,
    Stop = 1,
};

enum class Result : int32_t {
    OK = 0,
    ErrorDisconnected = -899,
};

class AudioStream {};

class AudioStreamDataCallback {
public:
    virtual ~AudioStreamDataCallback() = default;
    virtual DataCallbackResult onAudioReady(
        AudioStream* stream,
        void* audioData,
        int32_t numFrames) = 0;
};

class AudioStreamErrorCallback {
public:
    virtual ~AudioStreamErrorCallback() = default;
    virtual void onErrorAfterClose(AudioStream* stream, Result error) = 0;
};

}  // namespace oboe
