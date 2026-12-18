import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../images/jpeg_images.dart';

/// The most one request image may be before base64, as the harness that
/// talks to DeepSeek holds it (`DEFAULT_REQUEST_IMAGE_MAX_BYTES`).
const revisionMaxBytes = 2 * 1024 * 1024;

/// The qualities one request image is tried at, the highest first, until it
/// is small enough (`IMAGE_ENCODING_QUALITIES`'s idea).
const revisionQualities = [90, 80, 70, 60];

/// DeepSeek's vision grid: a 14-pixel patch, three patches to a token cell
/// along either axis, and 1024 tokens for one image (`image-tokens.ts`).
const _patchSize = 14;
const _downsampleRatio = 3;
const _cellSize = _patchSize * _downsampleRatio;
const _maxImageTokens = 1024;

/// The picture [bytes] as a request carries it: the dimensions DeepSeek's
/// vision grid keeps whole (see [deepSeekRequestImageDimensions]) and
/// [revisionMaxBytes] before base64, by scaling it and then encoding it at
/// the best of [revisionQualities] that fits (the smallest output when none
/// does). Null where it is already both, or is not a picture this can read.
Future<({Uint8List bytes, String mediaType})?> reviseImage(
  Uint8List bytes,
) async {
  if (bytes.length <= revisionMaxBytes) return null;
  final ui.Codec codec;
  try {
    codec = await ui.instantiateImageCodec(bytes);
  } on Object {
    return null;
  }
  try {
    final frame = await codec.getNextFrame();
    var image = frame.image;
    try {
      final target = deepSeekRequestImageDimensions(image.width, image.height);
      if (target.width != image.width || target.height != image.height) {
        final scaled = await ui.instantiateImageCodec(
          bytes,
          targetWidth: target.width,
          targetHeight: target.height,
        );
        try {
          image.dispose();
          image = (await scaled.getNextFrame()).image;
        } finally {
          scaled.dispose();
        }
      }
      ({Uint8List bytes, String mediaType})? smallest;
      for (final quality in revisionQualities) {
        final picture = await imageAsPicture(image, quality: quality);
        if (picture == null) continue;
        if (smallest == null || picture.bytes.length < smallest.bytes.length) {
          smallest = picture;
        }
        if (picture.bytes.length <= revisionMaxBytes) break;
      }
      return smallest;
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

/// The dimensions a request sends so DeepSeek keeps the whole picture: the
/// source itself where its patch-padded grid fits [_maxImageTokens], else its
/// aspect ratio at the solved grid's long edge. Small pictures are never
/// enlarged (`deepSeekRequestImageDimensions`).
({int width, int height}) deepSeekRequestImageDimensions(
  int width,
  int height,
) {
  final paddedWidth = _ceilDiv(width, _patchSize) * _patchSize;
  final paddedHeight = _ceilDiv(height, _patchSize) * _patchSize;
  final fits =
      _gridTokens(_gridCells(paddedHeight), _gridCells(paddedWidth)) <=
      _maxImageTokens;
  if (fits) return (width: width, height: height);
  final solved = _solveResizeRatio(height, width, _maxImageTokens);
  return _longEdgeDimensions(
    width,
    height,
    width >= height ? solved.width : solved.height,
  );
}

int _ceilDiv(int value, int divisor) => (value + divisor - 1) ~/ divisor;

/// Token cells along one padded pixel axis.
int _gridCells(int paddedLength) =>
    _ceilDiv(paddedLength ~/ _patchSize, _downsampleRatio);

/// Every row carries a separator, plus two framing tokens.
int _gridTokens(int gridHeight, int gridWidth) =>
    gridHeight * (gridWidth + 1) + 2;

/// The largest grid within [budget] tokens, aspect ratio kept: the solver
/// of DeepSeek's published calculator.
({int width, int height}) _solveResizeRatio(int height, int width, int budget) {
  final aspect = height / width;
  final idealGridWidth = math.sqrt((budget - 2) / aspect + 0.25) - 0.5;
  final idealGridHeight = idealGridWidth * aspect;
  if (idealGridWidth < 1) {
    return (width: _cellSize, height: (budget - 2) ~/ 2 * _cellSize);
  }
  if (idealGridHeight < 1) {
    return (width: ((budget - 2) ~/ 1 - 1) * _cellSize, height: _cellSize);
  }
  final gridWidth = idealGridWidth.truncate();
  final gridHeight = idealGridHeight.truncate();
  final scale = math.min(
    gridWidth * _cellSize / width,
    gridHeight * _cellSize / height,
  );
  return (
    width: (width * scale / _patchSize).truncate() * _patchSize,
    height: (height * scale / _patchSize).truncate() * _patchSize,
  );
}

/// [width] and [height] scaled so the longer side is [longEdge]; unchanged
/// where it is already no longer.
({int width, int height}) _longEdgeDimensions(
  int width,
  int height,
  int longEdge,
) {
  if (longEdge >= math.max(width, height)) {
    return (width: width, height: height);
  }
  return width >= height
      ? (
          width: longEdge,
          height: math.max(1, (longEdge * height / width).round()),
        )
      : (
          width: math.max(1, (longEdge * width / height).round()),
          height: longEdge,
        );
}
