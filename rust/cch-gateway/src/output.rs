use std::{io, time::Duration};

use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::timeout;

use crate::link::{Frame, FrameSink};

pub(crate) type OutputQueue = mpsc::Sender<Output>;

pub(crate) enum Output {
    Ordered(Frame),
    Reply { generation: u64, frame: Frame },
    Barrier(oneshot::Sender<()>),
}

pub(crate) async fn write(
    mut sink: Box<dyn FrameSink>,
    mut queue: mpsc::Receiver<Output>,
    mut generation: watch::Receiver<u64>,
) -> io::Result<()> {
    while let Some(output) = queue.recv().await {
        match output {
            // TCP segments already emitted by smoltcp precede the RST on the wire.
            // Dropping one would send a reset beyond the guest's receive sequence.
            Output::Ordered(frame) => sink.send(frame).await?,
            Output::Reply {
                generation: expected,
                frame,
            } => {
                tokio::select! {
                    biased;
                    _ = generation.wait_for(|&current| current != expected) => {}
                    result = sink.send(frame) => result?,
                }
            }
            Output::Barrier(done) => {
                let _ = done.send(());
            }
        }
    }
    Ok(())
}

pub(crate) async fn flush(queue: &OutputQueue, limit: Duration) -> bool {
    timeout(limit, async {
        let (done, received) = oneshot::channel();
        if queue.send(Output::Barrier(done)).await.is_err() {
            return false;
        }
        received.await.is_ok()
    })
    .await
    .unwrap_or(false)
}

pub(crate) fn enqueue(queue: &OutputQueue, generation: u64, frame: Frame) {
    let _ = queue.try_send(Output::Reply { generation, frame });
}
