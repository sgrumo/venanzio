// Venanzio Browser Client
// Connects to the Phoenix Channel, sets up WebRTC, captures input.

(function () {
  "use strict";

  const { Socket } = Phoenix;

  // --- DOM Elements ---
  const video = document.getElementById("video");
  const startBtn = document.getElementById("start-btn");
  const stopBtn = document.getElementById("stop-btn");
  const tokenInput = document.getElementById("token-input");
  const gameSelect = document.getElementById("game-select");
  const statusEl = document.getElementById("status");
  const statsEl = document.getElementById("stats");

  // --- State ---
  let socket = null;
  let channel = null;
  let peerConnection = null;
  let statsInterval = null;

  // --- Status Helpers ---
  function setStatus(text, cls) {
    statusEl.textContent = text;
    statusEl.className = cls || "";
  }

  function log(...args) {
    console.log("[venanzio]", ...args);
  }

  // --- WebRTC Setup ---
  function createPeerConnection() {
    const pc = new RTCPeerConnection({
      iceServers: [{ urls: "stun:stun.l.google.com:19302" }],
    });

    pc.ontrack = (event) => {
      log("ontrack", event.track.kind);
      if (!video.srcObject) {
        video.srcObject = new MediaStream();
      }
      video.srcObject.addTrack(event.track);

      // Show unmute button when audio track arrives
      if (event.track.kind === "audio") {
        const unmuteBtn = document.getElementById("unmute-btn");
        if (unmuteBtn) unmuteBtn.style.display = "block";
      }
    };

    pc.onicecandidate = (event) => {
      if (event.candidate) {
        log("local ICE candidate", event.candidate.candidate.slice(0, 60));
        channel.push("ice_candidate", {
          candidate: {
            candidate: event.candidate.candidate,
            sdpMLineIndex: event.candidate.sdpMLineIndex,
            sdpMid: event.candidate.sdpMid,
          },
        });
      }
    };

    pc.oniceconnectionstatechange = () => {
      log("ICE state:", pc.iceConnectionState);
      if (pc.iceConnectionState === "connected" || pc.iceConnectionState === "completed") {
        setStatus("Connected", "connected");
      } else if (pc.iceConnectionState === "disconnected") {
        setStatus("Disconnected", "error");
      } else if (pc.iceConnectionState === "failed") {
        setStatus("Connection failed", "error");
      }
    };

    pc.onconnectionstatechange = () => {
      log("Connection state:", pc.connectionState);
    };

    // Add transceivers to receive video and audio
    pc.addTransceiver("video", { direction: "recvonly" });
    pc.addTransceiver("audio", { direction: "recvonly" });

    return pc;
  }

  async function startSignaling() {
    peerConnection = createPeerConnection();

    // Create offer
    const offer = await peerConnection.createOffer();
    await peerConnection.setLocalDescription(offer);
    log("SDP offer created");

    // Send offer to server
    channel
      .push("sdp_offer", {
        sdp: {
          type: offer.type,
          sdp: offer.sdp,
        },
      })
      .receive("ok", async (response) => {
        log("SDP answer received");
        const answer = new RTCSessionDescription({
          type: response.sdp.type,
          sdp: response.sdp.sdp,
        });
        await peerConnection.setRemoteDescription(answer);
        log("Remote description set");
      })
      .receive("error", (err) => {
        log("SDP offer failed:", err);
        setStatus("Signaling failed", "error");
      });
  }

  // --- Input Capture ---
  function setupInputCapture() {
    const container = document.getElementById("video-container");

    document.addEventListener("keydown", (e) => {
      if (!channel) return;
      e.preventDefault();
      channel.push("input", { type: "keydown", key: e.key });
    });

    document.addEventListener("keyup", (e) => {
      if (!channel) return;
      e.preventDefault();
      channel.push("input", { type: "keyup", key: e.key });
    });

    container.addEventListener("mousemove", (e) => {
      if (!channel) return;
      const rect = video.getBoundingClientRect();
      const scaleX = 1280 / rect.width;
      const scaleY = 720 / rect.height;
      channel.push("input", {
        type: "mousemove",
        x: Math.round((e.clientX - rect.left) * scaleX),
        y: Math.round((e.clientY - rect.top) * scaleY),
      });
    });

    container.addEventListener("mousedown", (e) => {
      if (!channel) return;
      e.preventDefault();
      const rect = video.getBoundingClientRect();
      const scaleX = 1280 / rect.width;
      const scaleY = 720 / rect.height;
      // X11 buttons: 1=left, 2=middle, 3=right
      const buttonMap = { 0: 1, 1: 2, 2: 3 };
      channel.push("input", {
        type: "mousedown",
        x: Math.round((e.clientX - rect.left) * scaleX),
        y: Math.round((e.clientY - rect.top) * scaleY),
        button: buttonMap[e.button] || 1,
      });
    });

    // Prevent context menu on right-click over video
    container.addEventListener("contextmenu", (e) => e.preventDefault());
  }

  // --- Stats ---
  function startStats() {
    statsInterval = setInterval(async () => {
      if (!peerConnection) return;
      const stats = await peerConnection.getStats();
      stats.forEach((report) => {
        if (report.type === "inbound-rtp" && report.kind === "video") {
          const fps = report.framesPerSecond || 0;
          const bytes = report.bytesReceived || 0;
          const packets = report.packetsReceived || 0;
          const lost = report.packetsLost || 0;
          const width = report.frameWidth || "?";
          const height = report.frameHeight || "?";
          statsEl.textContent =
            `${width}x${height} | ${fps} fps | ` +
            `${packets} pkts | ${lost} lost | ` +
            `${(bytes / 1024).toFixed(0)} KB`;
        }
      });
    }, 1000);
  }

  function stopStats() {
    clearInterval(statsInterval);
    statsInterval = null;
    statsEl.textContent = "";
  }

  // --- Session Lifecycle ---
  function start() {
    const token = tokenInput.value.trim();
    if (!token) {
      setStatus("Enter a token", "error");
      return;
    }

    const game = gameSelect.value;
    const sessionId = crypto.randomUUID();

    setStatus("Connecting...");
    startBtn.disabled = true;

    // Connect Phoenix Socket
    socket = new Socket("/socket", { params: { token } });
    socket.onError(() => setStatus("Socket error", "error"));
    socket.onClose(() => {
      if (channel) setStatus("Disconnected", "error");
    });
    socket.connect();

    // Join session channel
    channel = socket.channel(`session:${sessionId}`, { game });

    // Listen for server ICE candidates (register once, before join)
    channel.on("network_stats", (stats) => {
      const el = document.getElementById("network-stats");
      if (el) {
        el.textContent =
          `Loss: ${(stats.fraction_lost / 256 * 100).toFixed(1)}% | ` +
          `RTT: ${stats.rtt_ms}ms | ` +
          `Jitter: ${stats.jitter} | ` +
          `Bitrate: ${(stats.current_bitrate / 1000).toFixed(0)} kbps`;
      }
    });

    channel.on("ice_candidate", (msg) => {
      log("server ICE candidate");
      if (peerConnection) {
        peerConnection.addIceCandidate(
          new RTCIceCandidate({
            candidate: msg.candidate.candidate,
            sdpMLineIndex: msg.candidate.sdpMLineIndex,
            sdpMid: msg.candidate.sdpMid,
          })
        );
      }
    });

    channel
      .join()
      .receive("ok", () => {
        log("Joined session:", sessionId);
        stopBtn.disabled = false;

        // Only start WebRTC once (Phoenix channels auto-rejoin)
        if (peerConnection) {
          log("Already have PeerConnection, skipping signaling");
          return;
        }

        setStatus("Joined, starting WebRTC...");
        startSignaling();
        startStats();
      })
      .receive("error", (err) => {
        log("Join failed:", err);
        setStatus("Join failed: " + (err.reason || "unknown"), "error");
        startBtn.disabled = false;
      });

    setupInputCapture();
  }

  function stop() {
    stopStats();

    if (peerConnection) {
      peerConnection.close();
      peerConnection = null;
    }

    if (channel) {
      channel.leave();
      channel = null;
    }

    if (socket) {
      socket.disconnect();
      socket = null;
    }

    video.srcObject = null;
    setStatus("Disconnected");
    startBtn.disabled = false;
    stopBtn.disabled = true;
  }

  // --- Wire up buttons ---
  startBtn.addEventListener("click", start);
  stopBtn.addEventListener("click", stop);

  const unmuteBtn = document.getElementById("unmute-btn");
  if (unmuteBtn) {
    unmuteBtn.addEventListener("click", () => {
      video.muted = false;
      unmuteBtn.style.display = "none";
    });
  }
})();
