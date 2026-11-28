/****************************************************************************
 Copyright (c) 2014-2016 Chukong Technologies Inc.
 Copyright (c) 2017-2023 Xiamen Yaji Software Co., Ltd.

 http://www.cocos.com

 Permission is hereby granted, free of charge, to any person obtaining a copy
 of this software and associated documentation files (the "Software"), to deal
 in the Software without restriction, including without limitation the rights to
 use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
 of the Software, and to permit persons to whom the Software is furnished to do so,
 subject to the following conditions:

 The above copyright notice and this permission notice shall be included in
 all copies or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
 THE SOFTWARE.
****************************************************************************/

#define LOG_TAG "AudioPlayer"

#include "audio/oalsoft/AudioPlayer.h"
#include <cstdlib>
#include <cstring>
#include "audio/common/decoder/AudioDecoder.h"
#include "audio/common/decoder/AudioDecoderManager.h"
#include "audio/include/AudioEngine.h"
#include "audio/oalsoft/AudioCache.h"
#include "audio/oalsoft/AudioEngine-soft.h"
#include "base/Log.h"
#include "base/memory/Memory.h"
#include "base/std/container/vector.h"

using namespace cc; // NOLINT

namespace {
unsigned int gIdIndex = 0;
}

AudioPlayer::AudioPlayer()
: _audioCache(nullptr),
  _pitch(1.0F),
  _finishCallbak(nullptr),
  _isDestroyed(false),
  _removeByAudioEngine(false),
  _ready(false),
  _currTime(0.0F),
  _streamingSource(false),
  _rotateBufferThread(nullptr),
  _timeDirty(false),
  _isRotateThreadExited(false),
  _id(++gIdIndex) {
    memset(_bufferIds, 0, sizeof(_bufferIds));
}

AudioPlayer::~AudioPlayer() {
    // CC_LOG_DEBUG("~AudioPlayer() (%p), id=%u", this, _id);
    destroy();

    if (_streamingSource) {
        alDeleteBuffers(bufferCount(), _bufferIds);
    }
}

void AudioPlayer::destroy() {
    if (_isDestroyed) {
        return;
    }

    // CC_LOG_DEBUG("AudioPlayer::destroy begin, id=%u", _id);

    _isDestroyed = true;

    do {
        if (_audioCache != nullptr) {
            if (_audioCache->_state == AudioCache::State::INITIAL) {
                CC_LOG_INFO("AudioPlayer::destroy, id=%u, cache isn't ready!", _id);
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
                CC_LOG_DEBUG("rotateBufferThread exited!");
            }
        }
    } while (false);

    // CC_LOG_DEBUG("Before alSourceStop");
    alSourceStop(_alSource);
    CHECK_AL_ERROR_DEBUG();
    // CC_LOG_DEBUG("Before alSourcei");
    alSourcei(_alSource, AL_BUFFER, 0);
    CHECK_AL_ERROR_DEBUG();

    _removeByAudioEngine = true;

    _ready = false;
    // CC_LOG_DEBUG("AudioPlayer::destroy end, id=%u", _id);
}

void AudioPlayer::setCache(AudioCache *cache) {
    _audioCache = cache;
}

bool AudioPlayer::play2d() {
    _play2dMutex.lock();
    //CC_LOG_INFO("AudioPlayer::play2d, _alSource: %u, player id=%u", _alSource, _id);

    /*********************************************************************/
    /*       Note that it may be in sub thread or in main thread.       **/
    /*********************************************************************/
    bool ret = false;
    do {
        if (_audioCache->_state != AudioCache::State::READY) {
            CC_LOG_ERROR("alBuffer isn't ready for play!");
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
                    alBufferData(_bufferIds[index], _audioCache->_format, _audioCache->_queBuffers[index],
                                 _audioCache->_queBufferSize[index], _audioCache->_sampleRate);
                }
                CHECK_AL_ERROR_DEBUG();
            } else {
                ALOGE("%s:alGenBuffers error code:%x", __FUNCTION__, alError);
                break;
            }
            _streamingSource = true;
        }

        {
            std::unique_lock<std::mutex> lk(_sleepMutex);
            if (_isDestroyed) {
                break;
            }

            if (_streamingSource) {
                alSourceQueueBuffers(_alSource, QUEUEBUFFER_NUM, _bufferIds);
                CHECK_AL_ERROR_DEBUG();
                _rotateBufferThread = ccnew std::thread(&AudioPlayer::rotateBufferThread, this,
                                                        _audioCache->_queBufferFrames * QUEUEBUFFER_NUM + 1);
            } else {
                alSourcei(_alSource, AL_BUFFER, _audioCache->_alBufferId);
                CHECK_AL_ERROR_DEBUG();
            }

            alSourcePlay(_alSource);
        }

        auto alError = alGetError();
        if (alError != AL_NO_ERROR) {
            ALOGE("%s:alSourcePlay error code:%x", __FUNCTION__, alError);
            break;
        }

        ALint state;
        alGetSourcei(_alSource, AL_SOURCE_STATE, &state);
        if (state != AL_PLAYING) {
            ALOGE("state isn't playing, %d, %s, cache id=%u, player id=%u", state, _audioCache->_fileFullPath.c_str(),
                  _audioCache->_id, _id);
            // abort playing if the state is incorrect
            break;
        }
        if (_pausedBeforeReady) alSourcePause(_alSource);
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
 * takes the next stretch of sound and goes back on. A source that played its queue dry is restarted (restartDry), unless
 * it is paused or the device lost its output: that stops every source, and AudioEngineImpl::recoverDevice plays them on
 * from where they were once it is back. False once `next` has no more; the queue then plays out.
 */
bool AudioPlayer::topUp(const std::function<bool()> &next, const std::function<void(ALuint)> &upload) {
    ALint state = 0;
    alGetSourcei(_alSource, AL_SOURCE_STATE, &state);
    if (state == AL_STOPPED) {
        return _streamPaused || !AudioEngineImpl::isOutputConnected() || restartDry(next, upload);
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
        // would queue it twice, and the queue would replay it; that stretch is skipped instead.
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
 * A stopped source that was meant to play: it played its queue dry (its thread fell behind: a busy machine, a slow
 * read). It is stopped for good and cleared of its queue first, as on Apple; a queue never heard goes back on as it is,
 * and one played dry takes the next stretch of sound in every buffer (silence past the end of the sound).
 * AudioEngineImpl::update keeps the player while its thread runs.
 */
bool AudioPlayer::restartDry(const std::function<bool()> &next, const std::function<void(ALuint)> &upload) {
    if (_played) {
        CC_LOG_WARNING("Audio stream ran out of buffers; restarting playback");
    } else {
        CC_LOG_WARNING("Audio stream did not start; playing it again");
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

void AudioPlayer::rotateBufferThread(int offsetFrame) {
    char *tmpBuffer = nullptr;
    AudioDecoder *decoder = AudioDecoderManager::createDecoder(_audioCache->_fileFullPath.c_str());
    do {
        BREAK_IF(decoder == nullptr || !decoder->open(_audioCache->_fileFullPath.c_str()));

        uint32_t framesRead = 0;
        const uint32_t framesToRead = _audioCache->_queBufferFrames;
        const uint32_t bytesPerFrame = decoder->getBytesPerFrame();
        const uint32_t bufferSize = framesToRead * bytesPerFrame;
        tmpBuffer = static_cast<char *>(malloc(bufferSize));
        memset(tmpBuffer, 0, bufferSize);

        if (offsetFrame != 0) {
            decoder->seek(offsetFrame);
        }

        // The file from where the queue ends, or from a time set meanwhile (_currTime is where the queue starts); false
        // at the end of one that does not loop, its stretch silence (readFixedFrames zeroes what it lacks).
        const std::function<bool()> next = [&] {
            if (_timeDirty) {
                _timeDirty = false;
                decoder->seek(static_cast<int>(_currTime * decoder->getSampleRate()));
            } else {
                _currTime += QUEUEBUFFER_TIME_STEP;
                if (_currTime > _audioCache->_duration) {
                    _currTime = _loop ? 0.0F : _audioCache->_duration;
                }
            }
            framesRead = decoder->readFixedFrames(framesToRead, tmpBuffer);
            if (framesRead == 0 && _loop) {
                decoder->seek(0);
                framesRead = decoder->readFixedFrames(framesToRead, tmpBuffer);
            }
            return framesRead > 0;
        };
        const std::function<void(ALuint)> upload = [&](ALuint buffer) {
            const uint32_t frames = framesRead > 0 ? framesRead : framesToRead;
            alBufferData(buffer, _audioCache->_format, tmpBuffer, static_cast<ALsizei>(frames * bytesPerFrame), static_cast<ALsizei>(decoder->getSampleRate()));
        };

        while (!_isDestroyed) {
            const bool more = topUp(next, upload);

            std::unique_lock<std::mutex> lk(_sleepMutex);
            if (_isDestroyed || !more) {
                break;
            }

            _sleepCondition.wait_for(lk, std::chrono::milliseconds(75));
        }

    } while (false);

    CC_LOG_INFO("Exit rotate buffer thread ...");
    if (decoder != nullptr) {
        decoder->close();
    }
    AudioDecoderManager::destroyDecoder(decoder);
    free(tmpBuffer);
    _isRotateThreadExited = true;
    CC_LOG_INFO("%s exited.\n", __FUNCTION__);
}

bool AudioPlayer::setLoop(bool loop) {
    if (!_isDestroyed) {
        _loop = loop;
        return true;
    }

    return false;
}

bool AudioPlayer::setTime(float time) {
    if (!_isDestroyed && time >= 0.0F && time < _audioCache->_duration) {
        _currTime = time;
        _timeDirty = true;

        return true;
    }
    return false;
}
