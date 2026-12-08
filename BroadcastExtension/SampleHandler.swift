//
//  SampleHandler.swift
//  BroadcastExtension
//
//  系统「录屏 / 直播」扩展的入口。用户从主 App 的录屏按钮（或控制中心）启动后，
//  iOS 把整屏画面按帧喂给这里；我们只关心视频，音频一律不碰——
//  这样高德的语音播报仍然从手机/头盔蓝牙出声，不会被我们抢走音频会话。
//

import ReplayKit
import CoreMedia

final class SampleHandler: RPBroadcastSampleHandler {

    private let pipeline = MirrorPipeline()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        pipeline.start()
    }

    override func broadcastPaused() {
        pipeline.pause()
    }

    override func broadcastResumed() {
        pipeline.resume()
    }

    override func broadcastFinished() {
        pipeline.stop()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        pipeline.handle(sampleBuffer)
    }
}
