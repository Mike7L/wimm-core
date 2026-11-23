#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

// clang -O2 -fobjc-arc -framework AVFoundation -framework Foundation -framework QuartzCore apple-bench.m -o /tmp/apple-bench
// /tmp/apple-bench short 5   (fresh process, one first request followed by five short/long pairs)
static void emit(NSDictionary *record) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:record options:NSJSONWritingSortedKeys error:nil];
    fwrite(json.bytes, 1, json.length, stdout);
    putchar('\n');
    fflush(stdout);
}

static BOOL hasSignal(AVAudioPCMBuffer *pcm) {
    AVAudioFrameCount count = pcm.frameLength;
    if (pcm.floatChannelData) {
        for (AVAudioFrameCount i = 0; i < count; i++) if (pcm.floatChannelData[0][i * pcm.stride] != 0) return YES;
    } else if (pcm.int16ChannelData) {
        for (AVAudioFrameCount i = 0; i < count; i++) if (pcm.int16ChannelData[0][i * pcm.stride] != 0) return YES;
    } else if (pcm.int32ChannelData) {
        for (AVAudioFrameCount i = 0; i < count; i++) if (pcm.int32ChannelData[0][i * pcm.stride] != 0) return YES;
    }
    return NO;
}

@interface Bench: NSObject
@property(strong) AVSpeechSynthesizer *synth;
@property(strong) AVSpeechSynthesisVoice *voice;
@property(strong) NSArray<NSString *> *plan;
@property(assign) NSUInteger index;
@property(assign) double setupMS;
@property(strong) NSURL *sampleURL;
@property(strong) AVAudioFile *sample;
@end

@implementation Bench
- (void)next {
    if (self.index == self.plan.count) exit(0);
    NSString *label = self.plan[self.index];
    NSString *phrase = [label isEqualToString:@"short"] ? @"Да, я слушаю." : @"Я сохранила заметку. Вечером мы сможем вернуться к разговору, проверить детали и выбрать следующий шаг.";
    AVSpeechUtterance *utterance = [AVSpeechUtterance speechUtteranceWithString:phrase];
    utterance.voice = self.voice;
    utterance.rate = 0.5;
    __block double first = 0, last = 0, audioSeconds = 0, rate = 0;
    __block NSInteger chunks = 0;
    __block long long frames = 0;
    __block BOOL ended = NO;
    NSUInteger request = self.index;
    double start = CACurrentMediaTime();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (request == self.index) { fprintf(stderr, "timed out on request %lu\n", (unsigned long)request); exit(2); }
    });
    [self.synth writeUtterance:utterance toBufferCallback:^(AVAudioBuffer *buffer) {
        double now = CACurrentMediaTime();
        AVAudioPCMBuffer *pcm = (AVAudioPCMBuffer *)buffer;
        @synchronized (utterance) {
            if (ended) return;
            if (pcm.frameLength) {
                if (self.sampleURL) {
                    NSError *error = nil;
                    if (!self.sample) self.sample = [[AVAudioFile alloc] initForWriting:self.sampleURL settings:pcm.format.settings commonFormat:pcm.format.commonFormat interleaved:pcm.format.interleaved error:&error];
                    if (!self.sample || ![self.sample writeFromBuffer:pcm error:&error]) {
                        fprintf(stderr, "Could not save sample: %s\n", error.localizedDescription.UTF8String);
                        exit(4);
                    }
                }
                if (first == 0 && hasSignal(pcm)) first = now;
                rate = pcm.format.sampleRate;
                frames += pcm.frameLength;
                audioSeconds += pcm.frameLength / rate;
                chunks++;
                last = now;
                return;
            }
            ended = YES;
            self.sample = nil;
            if (!first || !frames || !rate) { fprintf(stderr,"No valid PCM\n"); exit(3); }
            emit(@{@"voice": self.voice.identifier, @"phrase": label, @"request": @(request), @"first_signal_ms": @((first - start) * 1000), @"last_pcm_ms": @((last - start) * 1000), @"full_ms": @((now - start) * 1000), @"rtf": @((now - start) / audioSeconds), @"audio_s": @(audioSeconds), @"frames": @(frames), @"sample_rate": @(rate), @"chunks": @(chunks), @"setup_ms": @(self.setupMS), @"pid": @(NSProcessInfo.processInfo.processIdentifier)});
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ self.index++; [self next]; });
        }
    }];
}
@end

int main(int argc, char *argv[]) { @autoreleasepool {
    double start = CACurrentMediaTime();
    static Bench *bench;
    bench = [Bench new];
    // Optional final argument saves one request: apple-bench long 0 /path/to/sample.wav
    if (argc > 3) bench.sampleURL = [NSURL fileURLWithPath:@(argv[3])];
    bench.synth = [AVSpeechSynthesizer new];
    bench.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"ru-RU"];
    bench.setupMS = (CACurrentMediaTime() - start) * 1000;
    if (!bench.voice || ![bench.voice.language hasPrefix:@"ru"]) return 1;
    NSMutableArray *plan = [NSMutableArray arrayWithObject:(argc > 1 && strcmp(argv[1], "long") == 0 ? @"long" : @"short")];
    for (int i = 0; i < (argc > 2 ? atoi(argv[2]) : 5); i++) [plan addObjectsFromArray:@[@"short", @"long"]];
    bench.plan = plan;
    [bench next];
    [[NSRunLoop mainRunLoop] run];
    return 0;
} }
