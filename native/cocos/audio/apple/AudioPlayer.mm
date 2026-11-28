/****************************************************************************
 Copyright (c) 2014-2016 Chukong Technologies Inc.
 Copyright (c) 2017-2022 Xiamen Yaji Software Co., Ltd.

 http://www.cocos.com

 Permission is hereby granted, free of charge, to any person obtaining a copy
 of this software and associated engine source code (the "Software"), a limited,
 worldwide, royalty-free, non-assignable, revocable and non-exclusive license
 to use Cocos Creator solely to develop games on your target platforms. You shall
 not use Cocos Creator software for developing other software or tools that's
 used for developing games. You are not granted to publish, distribute,
 sublicense, and/or sell copies of Cocos Creator.

 The software or tools in this License Agreement are licensed, not sold.
 Xiamen Yaji Software Co., Ltd. reserves all rights not expressly granted to you.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
 THE SOFTWARE.
****************************************************************************/

#define LOG_TAG "AudioPlayer"

#include <algorithm>
#include <cmath>

#import <Foundation/Foundation.h>
#include "audio/apple/AudioCache.h"
#include "audio/apple/AudioDecoder.h"
#include "audio/apple/AudioPlayer.h"
#include "audio/include/AudioEngine.h"
#include "base/memory/Memory.h"
#include "base/std/container/vector.h"
#include "platform/FileUtils.h"

#ifdef VERY_VERY_VERBOSE_LOGGING
    #define ALOGVV ALOGV
#else
    #define ALOGVV(...) \
        do {            \
        } while (false)
#endif

using namespace cc;

namespace {
unsigned int __idIndex = 0;
}

AudioPlayer::AudioPlayer()
: _audioCache(nullptr), _pitch(1.0F), _finishCallbak(nullptr), _isDestroyed(false), _removeByAudioEngine(false), _ready(false), _currTime(0.0f), _streamingSource(false), _rotateBufferThread(nullptr), _timeDirty(false), _isRotateThreadExited(false), _id(++__idIndex) {
    memset(_bufferIds, 0, sizeof(_bufferIds));
}

AudioPlayer::~AudioPlayer() {
    ALOGVV("~AudioPlayer() (%p), id=%u", this, _id);
    destroy();

    if (_streamingSource) {
        alDeleteBuffers(bufferCount(), _bufferIds);
    }
}

void AudioPlayer::destroy() {
    if (_isDestroyed)
        return;

    ALOGVV("AudioPlayer::destroy begin, id=%u", _id);

    _isDestroyed = true;

    do {
        if (_audioCache != nullptr) {
            if (_audioCache->_state == AudioCache::State::INITIAL) {
                ALOGV("AudioPlayer::destroy, id=%u, cache isn't ready!", _id);
                break;
            }

            while (!_audioCache->_isLoadingFinished) {
                std::this_thread::sleep_for(std::chrono::milliseconds(5));
            }
        }

        // Wait for play2d to be finished.
        _play2dMutex.lock();
        _play2dMutex.unlock();

        if (_streamingSource) {
            if (_rotateBufferThread != nullptr) {
                while (!_isRotateThreadExited) {
                    _sleepCondition.notify_one();
                    std::this_thread::sleep_for(std::chrono::milliseconds(5));
                }

                if (_rotateBufferThread->joinable()) {
                    _rotateBufferThread->join();
                }

                delete _rotateBufferThread;
                _rotateBufferThread = nullptr;
                ALOGVV("rotateBufferThread exited!");

#if CC_PLATFORM == CC_PLATFORM_IOS
                // some specific OpenAL implement defects existed on iOS platform
                // refer to: https://github.com/cocos2d/cocos2d-x/issues/18597
                ALint sourceState;
                ALint bufferProcessed = 0;
                alGetSourcei(_alSource, AL_SOURCE_STATE, &sourceState);
                if (sourceState == AL_PLAYING) {
                    alGetSourcei(_alSource, AL_BUFFERS_PROCESSED, &bufferProcessed);
                    while (bufferProcessed < bufferCount()) {
                        std::this_thread::sleep_for(std::chrono::milliseconds(2));
                        alGetSourcei(_alSource, AL_BUFFERS_PROCESSED, &bufferProcessed);
                    }
                    alSourceUnqueueBuffers(_alSource, bufferCount(), _bufferIds);
                    CHECK_AL_ERROR_DEBUG();
                }
                ALOGVV("UnqueueBuffers Before alSourceStop");
#endif
            }
        }
    } while (false);

    ALOGVV("Before alSourceStop");
    alSourceStop(_alSource);
    CHECK_AL_ERROR_DEBUG();
    ALOGVV("Before alSourcei");
    alSourcei(_alSource, AL_BUFFER, 0);
    CHECK_AL_ERROR_DEBUG();

    _removeByAudioEngine = true;

    _ready = false;
    ALOGVV("AudioPlayer::destroy end, id=%u", _id);
}

void AudioPlayer::setCache(AudioCache *cache) {
    _audioCache = cache;
}

bool AudioPlayer::play2d() {
    _play2dMutex.lock();
    ALOGVV("AudioPlayer::play2d, _alSource: %u", _alSource);

    /*********************************************************************/
    /*       Note that it may be in sub thread or in main thread.       **/
    /*********************************************************************/
    bool ret = false;
    do {
        if (_audioCache->_state != AudioCache::State::READY) {
            ALOGE("alBuffer isn't ready for play!");
            break;
        }

        alSourcei(_alSource, AL_BUFFER, 0);
        CHECK_AL_ERROR_DEBUG();
        alSourcef(_alSource, AL_PITCH, _pitch);
        CHECK_AL_ERROR_DEBUG();
        alSourcef(_alSource, AL_GAIN, _volume);
        CHECK_AL_ERROR_DEBUG();
        alSourcei(_alSource, AL_LOOPING, AL_FALSE);
        CHECK_AL_ERROR_DEBUG();

        if (_audioCache->_queBufferFrames == 0) {
            if (_loop) {
                alSourcei(_alSource, AL_LOOPING, AL_TRUE);
                CHECK_AL_ERROR_DEBUG();
            }
        } else {
            if (_currTime > _audioCache->_duration) {
                _currTime = 0.F; // Target current start time is invalid, reset to 0.
            }
            alGenBuffers(QUEUEBUFFER_NUM, _bufferIds);

            auto alError = alGetError();
            if (alError == AL_NO_ERROR) {
                for (int index = 0; index < QUEUEBUFFER_NUM; ++index) {
                    alBufferData(_bufferIds[index], _audioCache->_format, _audioCache->_queBuffers[index], _audioCache->_queBufferSize[index], _audioCache->_sampleRate);
                }
                CHECK_AL_ERROR_DEBUG();
            } else {
                ALOGE("%s:alGenBuffers error code:%x", __PRETTY_FUNCTION__, alError);
                break;
            }
            _streamingSource = true;
        }

        {
            std::unique_lock<std::mutex> lk(_sleepMutex);
            if (_isDestroyed)
                break;

            if (_streamingSource) {
                // To continuously stream audio from a source without interruption, buffer queuing is required.
                alSourceQueueBuffers(_alSource, QUEUEBUFFER_NUM, _bufferIds);
                CHECK_AL_ERROR_DEBUG();
                _rotateBufferThread = ccnew std::thread(&AudioPlayer::rotateBufferThread, this, _audioCache->_queBufferFrames * QUEUEBUFFER_NUM + 1);
            } else {
                alSourcei(_alSource, AL_BUFFER, _audioCache->_alBufferId);
                CHECK_AL_ERROR_DEBUG();
            }

            alSourcePlay(_alSource);
        }

        auto alError = alGetError();
        if (alError != AL_NO_ERROR) {
            ALOGE("%s:alSourcePlay error code:%x", __PRETTY_FUNCTION__, alError);
            break;
        }
        /** Due to the bug of OpenAL, when the second time OpenAL trying to mix audio into bus, the mRampState become kRampingComplete, and for those oalSource whose mRampState == kRampingComplete, nothing happens.
         * OALSource::Play{
         *      switch(mState){
         *       case kTransitionToStop:
         *       case kTransitionToStop:
         *         if(mRampState != kRampingComplete){..}
         *         break;
         *      }
         * }
         * So the assert here will trigger this bug as aolSource is reused.
         * Replace OpenAL with AVAudioEngine on V3.6 mightbe helpful
        */
//        CC_ASSERT_EQ(state, AL_PLAYING);
        _ready = true;
        ret = true;
    } while (false);

    if (!ret) {
        _removeByAudioEngine = true;
    }

    _play2dMutex.unlock();
    return ret;
}

bool AudioPlayer::playStream() {
    std::lock_guard<std::mutex> lock(_play2dMutex);
    const uint32_t sampleRate = _source->getSampleRate();
    alSourcei(_alSource, AL_BUFFER, 0);
    alSourcef(_alSource, AL_PITCH, _pitch);
    alSourcef(_alSource, AL_GAIN, _volume);
    alSourcei(_alSource, AL_LOOPING, AL_FALSE);
    alGenBuffers(STREAM_BUFFER_NUM, _bufferIds);
    if (alGetError() != AL_NO_ERROR) {
        return false;
    }
    _streamingSource = true;
    ccstd::vector<int16_t> data(static_cast<size_t>(STREAM_BUFFER_FRAMES) * 2);
    for (int index = 0; index < STREAM_BUFFER_NUM; ++index) {
        _source->read(data.data(), STREAM_BUFFER_FRAMES);
        alBufferData(_bufferIds[index], AL_FORMAT_STEREO16, data.data(), static_cast<ALsizei>(data.size() * sizeof(int16_t)), static_cast<ALsizei>(sampleRate));
    }
    alSourceQueueBuffers(_alSource, STREAM_BUFFER_NUM, _bufferIds);
    alSourcePlay(_alSource);
    if (alGetError() != AL_NO_ERROR) {
        return false;
    }
    _rotateBufferThread = ccnew std::thread(&AudioPlayer::streamThread, this);
    _ready = true;
    return true;
}

/**
 * Keeps a file's or a stream's queue full, from its thread: each buffer the source has played comes off the queue,
 * takes the next stretch of sound and goes back on. A source that played its queue dry is restarted (restartDry) unless
 * it is paused. One that reads as paused is topped up too: iOS plays on the queue of a source it reports as paused
 * while the app is not fully in the foreground. False once `next` has no more; the queue then plays out.
 */
bool AudioPlayer::topUp(const std::function<bool()> &next, const std::function<void(ALuint)> &upload) {
    ALint state = 0;
    alGetSourcei(_alSource, AL_SOURCE_STATE, &state);
    if (state == AL_STOPPED) {
        return _streamPaused || restartDry(next, upload);
    }
    if (state != AL_PLAYING && state != AL_PAUSED) {
        return true;
    }
    _played = _played || state == AL_PLAYING;
    ALint processed = 0;
    alGetSourcei(_alSource, AL_BUFFERS_PROCESSED, &processed);
    for (; processed > 0; --processed) {
        if (!next()) {
            return false;
        }
        // A buffer that does not come off leaves this 0. Refilling the one last queued instead (what an unset ID held)
        // was refused as in use, and queued it twice, so the queue replayed it; that stretch is skipped instead.
        ALuint buffer = 0;
        alSourceUnqueueBuffers(_alSource, 1, &buffer);
        if (buffer == 0 || !alIsBuffer(buffer)) {
            alGetError();
            break;
        }
        upload(buffer);
        alSourceQueueBuffers(_alSource, 1, &buffer);
        // OpenAL keeps one error for every thread: read here, it is not taken by another sound's call as its own.
        alGetError();
    }
    return true;
}

/**
 * A stopped source that was meant to play: it played its queue dry (its thread fell behind: a busy device, App Nap), or
 * on macOS its play was not taken (a source reused soon after a stop that was still fading it out, which OpenAL leaves
 * stopped). Either way it is stopped for good and cleared of its queue first: OpenAL still holds the buffers of a play
 * not taken, and refused them refilled in place (AL_INVALID_OPERATION, after waiting), so the queue replayed them as
 * they were. A queue never heard goes back on as it is; one played dry takes the next stretch of sound in every buffer
 * (silence past the end of the sound). AudioEngineImpl::update keeps the player while its thread runs.
 */
bool AudioPlayer::restartDry(const std::function<bool()> &next, const std::function<void(ALuint)> &upload) {
    if (_played) {
        ALOGW("Audio stream ran out of buffers; restarting playback");
    } else {
        ALOGW("Audio stream did not start; playing it again");
    }
    alSourceStop(_alSource);
    alSourcei(_alSource, AL_BUFFER, 0);
    bool more = true;
    if (_played) {
        for (int index = 0; index < bufferCount(); ++index) {
            more = more && next();
            upload(_bufferIds[index]);
        }
    }
    alSourceQueueBuffers(_alSource, bufferCount(), _bufferIds);
    alSourcePlay(_alSource);
    alGetError();
    return more;
}

void AudioPlayer::streamThread() {
    const auto sampleRate = static_cast<ALsizei>(_source->getSampleRate());
    ccstd::vector<int16_t> data(static_cast<size_t>(STREAM_BUFFER_FRAMES) * 2);
    const auto bytes = static_cast<ALsizei>(data.size() * sizeof(int16_t));
    // A stream ends only when stopped.
    const std::function<bool()> next = [&] {
        _source->read(data.data(), STREAM_BUFFER_FRAMES);
        return true;
    };
    const std::function<void(ALuint)> upload = [&](ALuint buffer) {
        alBufferData(buffer, AL_FORMAT_STEREO16, data.data(), bytes, sampleRate);
    };
    const auto wait = std::chrono::milliseconds(STREAM_REFILL_MS);
    while (!_isDestroyed) {
        topUp(next, upload);
        std::unique_lock<std::mutex> lk(_sleepMutex);
        if (_isDestroyed) {
            break;
        }
        _sleepCondition.wait_for(lk, wait);
    }
    _isRotateThreadExited = true;
}

// rotateBufferThread is used to rotate alBufferData for _alSource when playing big audio file
void AudioPlayer::rotateBufferThread(int offsetFrame) {
    char *tmpBuffer = nullptr;
    AudioDecoder decoder;
    long long rotateSleepTime = static_cast<long long>(QUEUEBUFFER_TIME_STEP * 1000) / 2;
    do {
        BREAK_IF(!decoder.open(_audioCache->_fileFullPath.c_str()));

        uint32_t framesRead = 0;
        const uint32_t framesToRead = _audioCache->_queBufferFrames;
        const uint32_t bytesPerFrame = decoder.getBytesPerFrame();
        const uint32_t bufferSize = framesToRead * bytesPerFrame;
        tmpBuffer = (char *)malloc(bufferSize);
        memset(tmpBuffer, 0, bufferSize);

        if (offsetFrame != 0) {
            decoder.seek(offsetFrame);
        }

        // The file from where the queue ends, or from a time set meanwhile (_currTime is where the queue starts);
        // false at the end of one that does not loop, its stretch silence (readFixedFrames zeroes what it lacks).
        const std::function<bool()> next = [&] {
            if (_timeDirty) {
                _timeDirty = false;
                decoder.seek(static_cast<uint32_t>(_currTime * decoder.getSampleRate()));
            } else {
                _currTime += QUEUEBUFFER_TIME_STEP;
                if (_currTime > _audioCache->_duration) {
                    _currTime = _loop ? 0.0F : _audioCache->_duration;
                }
            }
            framesRead = decoder.readFixedFrames(framesToRead, tmpBuffer);
            if (framesRead == 0 && _loop) {
                decoder.seek(0);
                framesRead = decoder.readFixedFrames(framesToRead, tmpBuffer);
            }
            return framesRead > 0;
        };
        const std::function<void(ALuint)> upload = [&](ALuint buffer) {
            const uint32_t frames = framesRead > 0 ? framesRead : framesToRead;
            alBufferData(buffer, _audioCache->_format, tmpBuffer, static_cast<ALsizei>(frames * bytesPerFrame), static_cast<ALsizei>(decoder.getSampleRate()));
        };

        while (!_isDestroyed) {
            std::unique_lock<std::mutex> timeLock(_timeMutex);
            const bool more = topUp(next, upload);
            timeLock.unlock();
            std::unique_lock<std::mutex> lk(_sleepMutex);
            if (_isDestroyed || !more) {
                break;
            }

            // Poll at half a buffer interval; OpenAL notifications can outlive source teardown.
            _sleepCondition.wait_for(lk, std::chrono::milliseconds(rotateSleepTime));
        }

    } while (false);

    ALOGVV("Exit rotate buffer thread ...");
    decoder.close();
    free(tmpBuffer);
    _isRotateThreadExited = true;
}

bool AudioPlayer::setLoop(bool loop) {
    if (!_isDestroyed) {
        _loop = loop;
        return true;
    }

    return false;
}

bool AudioPlayer::setTime(float time) {
    std::lock_guard<std::mutex> lock(_timeMutex);
    if (!_isDestroyed && time >= 0.0f && time < _audioCache->_duration) {
        _currTime = time;
        _timeDirty = true;

        return true;
    }
    return false;
}

float AudioPlayer::getTime() {
    std::lock_guard<std::mutex> lock(_timeMutex);
    if (_timeDirty) return _currTime;

    // _currTime is the start of the queued buffers, not the audible position.
    ALfloat offset = 0.0F;
    alGetSourcef(_alSource, AL_SEC_OFFSET, &offset);
    const float time = _currTime + (alGetError() == AL_NO_ERROR ? offset : 0.0F);
    if (_loop && _audioCache->_duration > 0.0F) {
        return std::fmod(time, _audioCache->_duration);
    }
    return std::min(time, _audioCache->_duration);
}
