#!/bin/bash
# Downloads TensorFlow's trained 8-bit MobileNet-V2 (Apache 2.0, 43 MB) and keeps the .tflite file in deps/.
# Also fetches one ImageNet sample photo into photos/ for 'make check-photo'; neither is kept in git.
set -euo pipefail
cd "$(dirname "$0")/.."
F=mobilenet_v2_1.0_224_quant
mkdir -p deps
curl -fL -o deps/$F.tgz https://storage.googleapis.com/download.tensorflow.org/models/tflite_11_05_08/$F.tgz
tar xzf deps/$F.tgz -C deps --wildcards "*$F.tflite"
rm deps/$F.tgz
echo "f08d447cde49b4e0446428aa921aff0a14ea589fa9c5817b31f83128e9a43c1d  deps/$F.tflite" | sha256sum -c
mkdir -p photos
P=n01443537_goldfish.JPEG
curl -fL -o photos/$P https://raw.githubusercontent.com/EliSchwartz/imagenet-sample-images/master/$P
echo "61ff9f1e0c4ed5906efed08c19d0c501b5ba75e45df77818d533a28e825341aa  photos/$P" | sha256sum -c
