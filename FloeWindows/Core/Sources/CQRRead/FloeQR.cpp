// SPDX-License-Identifier: MPL-2.0
#if !defined(NDEBUG) || defined(PRINT_DEBUG)
#error The QR reader must never write diagnostic images.
#endif
#include "FloeQR.h"
#include "ReadBarcode.h"
#include <cstring>
#include <iterator>
#include <vector>

namespace {
// ReadBarcodes ranks only 256 finder triples. For dense sheets use the
// whitespace gutters as non-overlapping crop boundaries, never equal text.
std::vector<int> cuts(const std::vector<uint8_t>& ink)
{
    std::vector<int> bounds{0};
    int last = -1;
    for (int i = 0; i < static_cast<int>(ink.size()); ++i) {
        if (!ink[i]) continue;
        if (last >= 0 && i - last > 8) bounds.push_back((last + i + 1) / 2);
        last = i;
    }
    bounds.push_back(static_cast<int>(ink.size()));
    return bounds;
}

ZXing::Barcodes readSheet(const ZXing::ImageView& image, const ZXing::ReaderOptions& options)
{
    std::vector<uint8_t> rows(image.height()), columns(image.width());
    for (int y = 0; y < image.height(); ++y)
        for (int x = 0; x < image.width(); ++x)
            if (*image.data(x, y) < 250)
                rows[y] = columns[x] = 1;
    const auto xs = cuts(columns), ys = cuts(rows);
    const auto cells = (xs.size() - 1) * (ys.size() - 1);
    if (cells < 4 || cells > 128)
        return ZXing::ReadBarcodes(image, options);
    ZXing::Barcodes result;
    for (size_t y = 1; y < ys.size(); ++y) {
        for (size_t x = 1; x < xs.size(); ++x) {
            auto view = image.cropped(xs[x-1], ys[y-1], xs[x]-xs[x-1], ys[y]-ys[y-1]);
            if (view.width() < 21 || view.height() < 21) continue;
            auto items = ZXing::ReadBarcodes(view, options);
            result.insert(result.end(), std::make_move_iterator(items.begin()), std::make_move_iterator(items.end()));
            if (result.size() > FloeQRItems) return result;
        }
    }
    if (result.empty()) return ZXing::ReadBarcodes(image, options);
    return result;
}
}


int floeReadQR(const uint8_t *pixels, size_t length, int width, int height,
               uint8_t *output, size_t capacity, uint16_t *sizes, size_t slots)
{
    if (!pixels || !output || !sizes || width < 1 || width > 4096 || height < 1 || height > 4096 ||
        length > 8000000 || length != static_cast<size_t>(width * height))
        return FloeQRLimit;
    try {
        ZXing::ReaderOptions options;
        options.setFormats(ZXing::BarcodeFormat::QRCode).setMaxNumberOfSymbols(FloeQRItems + 1);
        const auto codes = readSheet({pixels, width, height, ZXing::ImageFormat::Lum}, options);
        if (codes.size() > FloeQRItems)
            return FloeQRLimit;
        int count = 0;
        for (const auto& code : codes) {
            if (!code.isValid() || code.format() != ZXing::BarcodeFormat::QRCode)
                continue;
            switch (code.contentType()) {
            case ZXing::ContentType::Binary:
            case ZXing::ContentType::Mixed:
            case ZXing::ContentType::UnknownECI:
                continue;
            default:
                break;
            }
            const auto text = code.text(ZXing::TextMode::Plain);
            if (text.size() > FloeQRBytes)
                continue;
            if (static_cast<size_t>(count) >= slots || text.size() > capacity)
                return FloeQRLimit;
            sizes[count++] = static_cast<uint16_t>(text.size());
            std::memcpy(output, text.data(), text.size());
            output += text.size();
            capacity -= text.size();
        }
        return count;
    } catch (...) {
        return FloeQRUnavailable;
    }
}
