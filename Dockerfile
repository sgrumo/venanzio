FROM elixir:1.19-slim

RUN apt-get update && apt-get install -y \
    # X11 and Xvfb
    xvfb \
    x11-utils \
    x11-apps \
    xdotool \
    xterm \
    openbox \
    # Build tools for Rust NIFs
    curl \
    build-essential \
    pkg-config \
    # X11 dev headers for Rust NIF compilation
    libx11-dev \
    libxtst-dev \
    libxext-dev \
    # H.264 encoder libraries
    libx264-dev \
    # OpenSSL + libsrtp for ex_webrtc/ex_dtls
    libssl-dev \
    libsrtp2-dev \
    # Audio (PulseAudio + Opus)
    pulseaudio \
    libopus-dev \
    libpulse-dev \
    # FFmpeg
    ffmpeg \
    # Test game
    neverball \
    && rm -rf /var/lib/apt/lists/*

# Install Rust
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
ENV PATH="/root/.cargo/bin:${PATH}"

# Install hex and rebar
RUN mix local.hex --force && mix local.rebar --force

WORKDIR /app

# Cache deps
COPY mix.exs mix.lock* ./
RUN mix deps.get && mix deps.compile

# Copy the rest
COPY . .

# Compile Rust NIFs inside Docker
ENV COMPILE_NIF=true
RUN mix compile

# Add /usr/games to PATH so neverball etc. are available
ENV PATH="/usr/games:${PATH}"

# Configure neverball to run at 1280x720 fullscreen
RUN mkdir -p /root/.neverball && \
    printf "fullscreen  1\nwidth       1280\nheight      720\n" > /root/.neverball/neverballrc

EXPOSE 4000

CMD ["mix", "phx.server"]
