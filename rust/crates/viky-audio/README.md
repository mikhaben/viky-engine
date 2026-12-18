# viky-audio

Decides which captured samples a client may use. It owns no device and starts no thread. The host
captures audio, serializes calls and passes 16 kHz mono Float32 packets with their capture time.

## One capture, start to finish

1. Resolve the device natively, then `Arbiter::acquire(device, owner)`. A held device returns `Busy`,
   even for the same owner.
2. Open the native graph and pass every packet to `Arbiter::admit(lease, &packet)`. Use only
   `Admitted::audio()`. A refusal means none of that packet may be used.
3. To pause or resume call `Arbiter::pause(lease, at_ns, paused)`, with `at_ns` on the clock that
   stamps the packets.
4. To keep the tail on Stop, close the native graph, admit the packets it had already queued, then
   `release`. To discard, `revoke` first, close the graph, then `release`.

`revoke` stops admission at once but keeps the device busy. Only `release` frees it, so call it after
the native graph has closed. Both ignore a lease that was already released or replaced.

## Contracts

| Type | Guarantee |
| --- | --- |
| `Lease` | A process-unique generation. `from_generation` rebuilds it across a C boundary. `Arbiter::live_leases` tells a host whether it may close the arbiter. |
| `GraphEpoch` | Admitting a newer epoch retires every older one. `retire_graph` does the same before the next graph opens. |
| `rebind` | The only way audio from another device is admitted. It returns a new lease, keeps the pause and the sample clock, and fails if another owner holds the device. Moving to another device retires the graph in use, so a late packet from the old device is `StaleGraph`, never a reason to move back. |
| Pause edges | A sample that overlaps a pause by any amount is excluded. Once a pause could cover it, a packet without a capture time is excluded until a timed packet lands after the resume. |
| `Segment::gap` | What separates this audio from the previous admitted audio: a pause, a new graph, and the number of samples missing from the source positions. |
| `AudioFailure::code` | Stable identifiers for the host's failure type. |

## Budgets

Every limit comes from the caller. `SampleBudget::within` nests a queue or session under a process
budget, and a `Reservation` returns its samples when dropped. `AudioQueue` reserves before copying.
After `PushFailure::Overflow` close the queue with the failure. The consumer still gets the accepted
audio and then that terminal, which needs no capacity.

`Admitted` borrows the packet. Hosts that retain a take copy from it and hold a `Reservation` for the
copy.

## Voice activation

`Activator` moves `Armed → Capturing → Draining → Armed | Disarmed`. Feed it each `Admitted`.

- `arm(lease, at_ns)` ignores audio captured before `at_ns`. It also ignores untimed audio until a
  timed sample proves capture after arming. A microphone that never reports a capture time therefore
  produces no `Level` event, which is the signal for a first-sample timeout.
- Levels use fixed windows, so edges land on the same samples for any packet size. Digital silence is
  negative infinity dBFS.
- `Started` is the end of the attack. Later audio arrives as `Audio`. Earlier audio is available only
  when the caller opted in with `with_pre_roll`. It stays in memory and arrives once in `Started`.
- Pauses, graph changes, lost samples, capture end and disarm clear the pre-roll. Call
  `clear_pre_roll` when pausing to drop it before the next packet.
- After a pause during a capture, silence cannot end it until speech returns.
- `disarm` ends a running capture and keeps its audio. Call `drained` when the take has let go of the
  microphone. Nothing rearms after `disarm` without a new `arm`.
- A `rebind` makes the armed lease stale. Call `follow(old, new)` to stay armed, or to keep a running
  capture, on the new device. It clears the pre-roll and the attack.

## Apple packets

`AppleAudioInput` supplies packets that map field for field onto `Packet`.

```swift
let device = try input.resolveInputDevice(selection)
let packets = try await input.startTimestamped(on: device, capacitySamples: capacity)
for try await packet in packets { }
await input.stop()
```

- Acquire the lease for `device.uid` between the first two calls. `device.match` is `.systemDefault`
  when an explicit pin was missing, so the host can refuse that before any audio is captured.
- Read pause and arm times from `AppleAudioInput.captureClockNanoseconds`.
- The graph must bind `device.uid` or the start fails. An explicit pin then stays on that device. A
  pin that disappears blocks input during the existing rebuild retries, then throws
  `input-device-lost`.
- A `.systemDefault` capture follows the default device under a new epoch and UID. `admit` refuses it
  as `WrongDevice` until the host calls `rebind`.
- `setPreferredDevice` authorizes the newly selected device. Packets carry its UID, so it needs
  `rebind` as well.
- Each packet is checked against the current graph and device when it is read. Audio dropped by a
  rebuild or a failed conversion leaves a hole in `startSample`, which becomes `Gap::lost_samples`.
- Overflow throws `timestamped-input-overflow` after the accepted packets. A second start throws
  `timestamped-input-superseded` to the first reader.
- `stop` lets the reader drain packets already captured. If the device is gone at that moment, the
  unread tail is dropped and reported as `input-device-lost`. Treat it as a truncated tail and keep
  the admitted prefix.
