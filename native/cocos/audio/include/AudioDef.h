/****************************************************************************
 Copyright (c) 2016 Chukong Technologies Inc.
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

#pragma once
#include <cstdint>
#include <functional>
enum class AudioDataFormat {
    UNKNOWN = 0,
    SIGNED_8,
    UNSIGNED_8,
    SIGNED_16,
    UNSIGNED_16,
    SIGNED_32,
    UNSIGNED_32,
    FLOAT_32,
    FLOAT_64,
};
struct PCMHeader {
    uint32_t totalFrames{0};
    uint32_t bytesPerFrame{0};
    uint32_t sampleRate{0};
    uint32_t channelCount{0};
    AudioDataFormat dataFormat{AudioDataFormat::UNKNOWN};
};

namespace cc {
// The buffers an OpenAL stream (AudioEngine::playStream) plays through: short ones, topped up often, for what the game
// changes in a stream to be heard soon. They queue STREAM_BUFFER_NUM * STREAM_BUFFER_FRAMES, 93 ms at 44.1 kHz: on an
// iPhone, Apple's OpenAL ran a queue of 4 dry about 15 times a second, and one of 6 not at all.
constexpr int STREAM_BUFFER_NUM = 8;
constexpr uint32_t STREAM_BUFFER_FRAMES = 512;
constexpr int STREAM_REFILL_MS = 5;
} // namespace cc
