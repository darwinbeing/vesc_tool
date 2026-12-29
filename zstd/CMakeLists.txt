# zstd_decoder.c includes zstddeclib.c, which is not compiled on its own.
target_sources(vesc_tool PRIVATE
    zstd_decoder.c zstdif.cpp
    zstd.h zstd_errors.h zstdif.h
)
