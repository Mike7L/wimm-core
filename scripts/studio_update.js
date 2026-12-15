// Run with osascript -l JavaScript. Only the addressed Studio may decide to quit.
ObjC.import('Foundation')

function run(args) {
    const center = $.NSDistributedNotificationCenter.defaultCenter
    const request = 'com.micha.wimm.studio.update.' + args[0]
    const token = ObjC.unwrap($.NSUUID.UUID.UUIDString)
    const deadline = $.NSDate.dateWithTimeIntervalSinceNow(5)
    let reply
    const observer = center.addObserverForNameObjectQueueUsingBlock(
        request + '.reply', token, $.NSOperationQueue.mainQueue,
        function (note) { reply = ObjC.unwrap(note.userInfo.objectForKey('status')) }
    )
    try {
        center.postNotificationNameObjectUserInfoDeliverImmediately(
            request, token, $({expires: deadline.timeIntervalSince1970}), true
        )
        while (!reply && deadline.timeIntervalSinceNow > 0) {
            $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.05))
        }
        if (reply === 'busy') throw Error('Studio is busy. Update deferred.')
        if (reply !== 'ready') throw Error('Studio did not confirm shutdown. Quit older versions manually.')
    } finally {
        center.removeObserver(observer)
    }
}
