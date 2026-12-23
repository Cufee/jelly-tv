# Third-party notices

JellyTV distributes source. Xcode fetches these packages separately:

- [TVKit f7797dc](https://github.com/Cufee/tv-kit/tree/f7797dc6bb1504641a89999722a481441bff7b88) supplies TVPlayerKit and TVUIKit under [MIT](https://github.com/Cufee/tv-kit/blob/f7797dc6bb1504641a89999722a481441bff7b88/LICENSE).
- [MPVKit 1.1.0-n9.0.2](https://github.com/mpvkit/MPVKit/tree/1.1.0-n9.0.2) supplies the `MPVKit` product. [Upstream](https://github.com/mpvkit/MPVKit/blob/1.1.0-n9.0.2/README.md#license) identifies this build as [LGPL v3](https://github.com/mpvkit/MPVKit/blob/1.1.0-n9.0.2/LICENSE). JellyTV does not link `MPVKit-GPL`.

The [package manifest](https://github.com/mpvkit/MPVKit/blob/1.1.0-n9.0.2/Package.swift) lists the binary downloads and checksums. The tvOS player links [mpv](https://github.com/mpv-player/mpv/blob/v0.41.0/Copyright), [FFmpeg](https://github.com/FFmpeg/FFmpeg/blob/n9.0.2/LICENSE.md), libass, FreeType, FriBidi, HarfBuzz, libunibreak, libbluray, uchardet, dav1d, uavs3d, libdovi, libplacebo, MoltenVK, shaderc, Little CMS, OpenSSL, GMP, Nettle, Hogweed and GnuTLS. Each retains its own terms.

The MIT license does not cover these libraries. Before distributing a linked app, check the exact build’s licenses and codec rights. Static linking can require providing notices, license texts, corresponding library sources, application code suitable for relinking with modified libraries and installation information. See [LGPL v3 §4](https://github.com/mpvkit/MPVKit/blob/1.1.0-n9.0.2/LICENSE#L79).

Jellyfin and Apple trademarks belong to their respective owners. Screenshots show an original demo library in the tvOS simulator.
