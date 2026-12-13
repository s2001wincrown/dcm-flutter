import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dcm/backend/constants.dart';
import 'package:dcm/backend/models/slideshow_data.dart';
import 'package:dcm/backend/utils/extensions.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:dcm/backend/utils/utils.dart';
import 'package:dcm/backend/xml_settings/xml_multi_image_setting.dart';
import 'package:dcm/widgets/slideshow_transition.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:transparent_image/transparent_image.dart';

class Slideshow extends StatefulWidget {
  final String imageFile;
  final Rect rect;
  final bool cached;

  const Slideshow(
      {super.key,
      required this.imageFile,
      required this.rect,
      this.cached = false});

  @override
  State<Slideshow> createState() => _SlideshowState();
}

class _SlideshowState extends State<Slideshow>
    with SingleTickerProviderStateMixin {
  int _currentIndex = 0;
  int? _previousIndex;
  SlideshowEffect _effect = SlideshowEffect.none;
  final Random _random = Random();
  late final AnimationController _transitionController;
  bool shouldExit = false;
  Timer? _timer;
  SlideShowData? _slideShowData;
  final List<String> imageUrls = [];

  @override
  void initState() {
    super.initState();
    _transitionController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );
    _transitionController.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        setState(() {
          _previousIndex = null;
        });
      }
    });
    if (widget.imageFile.isNotEmpty) {
      _startSlideshow();
    }
  }

  void _startSlideshow() async {
    logD('''Slideshow - _startSlideshow, image file: "${widget.imageFile}".''');
    parser(widget.imageFile);
    if (imageUrls.isEmpty) {
      logD(
          '''Slideshow - _startSlideshow failed, image file: "${widget.imageFile}" is invalid.''');
      return;
    }

    if (!widget.cached) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        preloadImages();
      });
    }

    if (imageUrls.length > 1) {
      /*_timer = Timer.periodic(
          Duration(
              seconds: _slideShowData == null ? 8 : _slideShowData!.nPerSecond),
          (timer) {
        setState(() {
          _currentIndex = (_currentIndex + 1) % imageUrls.length;
          logD(
              '''Slideshow - _currentIndex: $_currentIndex, images: "${imageUrls[_currentIndex]}".''');
        });
      });*/
      _timer = Timer(Duration.zero, () async {
        while (!shouldExit) {
          await Future.delayed(
              Duration(milliseconds: getImageDuration(_currentIndex)));
          if (shouldExit) break;
          await _finishTransition();
          if (shouldExit) break;
          final nextIndex = (_currentIndex + 1) % imageUrls.length;
          final effect = _resolveEffect(nextIndex);
          setState(() {
            _previousIndex = _currentIndex;
            _currentIndex = nextIndex;
            _effect = effect;
            logD(
                '''Slideshow - _currentIndex: $_currentIndex, images: "${imageUrls[_currentIndex]}".''');
          });
          if (effect != SlideshowEffect.none) {
            _transitionController.forward(from: 0);
          }
        }
      });
    } /*else {
      logD(
          '''Slideshow - _currentIndex: $_currentIndex, images: "${imageUrls[_currentIndex]}".''');
    }*/
  }

  int getImageDuration(int nIndex /* = 0*/) {
    if (_slideShowData != null &&
        _slideShowData!.arrDuration != null &&
        _slideShowData!.arrDuration!.length > nIndex) {
      return _slideShowData!.arrDuration![nIndex] * 1000;
    } else if (_slideShowData != null) {
      return _slideShowData!.nPerSecond * 1000;
    }

    return 8000;
  }

  Future<void> _finishTransition() async {
    if (!_transitionController.isAnimating) return;
    try {
      await _transitionController.forward().orCancel;
    } on TickerCanceled {
      // The slideshow was disposed while an animation was running.
    }
  }

  /// Resolve the transition configured for the next image.
  SlideshowEffect _resolveEffect(int nIndex) {
    if (_slideShowData?.bRandomTransition == true) {
      return randomSlideshowEffect(_random);
    }

    final transitions = _slideShowData?.arrTransition;
    if (transitions == null || transitions.isEmpty) {
      return SlideshowEffect.none;
    }

    String value;
    if (nIndex < transitions.length) {
      value = transitions[nIndex];
    } else {
      value = transitions.last;
    }

    if (value.trim().isEmpty) {
      return SlideshowEffect.fade;
    }
    return slideshowEffectFromString(value);
  }

  void parser(String filePath) {
    //Log.i(PlayerMainActivity.LOG_TAG, "slideshow parse step 1");
    if (path.extension(filePath).equalsIgnoreCase(".xml")) {
      //Log.i(PlayerMainActivity.LOG_TAG, "slideshow parse step 2");
      try {
        _slideShowData = XmlMultiImageSetting.loadByFilePath(filePath);
        //Log.i(PlayerMainActivity.LOG_TAG, "slideshow parse step 3");
        if (_slideShowData != null && _slideShowData!.arrImageFile != null) {
          //Log.i(PlayerMainActivity.LOG_TAG, "slideshow parse step 4");
          //WriteMessage(MSG_INFO, "Zone %d play Image %s step 2, Thread ID %d!!!", m_nZone, pZoneData.m_strZoneFile, 0);
          for (int i = 0; i < _slideShowData!.arrImageFile!.length; i++) {
            //Log.i(PlayerMainActivity.LOG_TAG, "slideshow parse step 5 " + i);
            String imageFilePath = Utils.getFilePath(
                _slideShowData!.arrImageFile!.elementAt(i),
                cIMAGETYPE,
                -1,
                null); //GetFilePath(pZoneData.m_arrImageFile.get(i), IMAGE_TYPE, DCMConstant.DCM_SINGLEIMAGE_TYPE);
            if (File(imageFilePath).existsSync()) {
              imageUrls.add(imageFilePath);
            } else {
              logE('''Slideshow - image file: "$imageFilePath" not found.''');
            }
          }
          //WriteMessage(MSG_INFO, "Zone %d play Image %s step 3, Thread ID %d!!!", m_nZone, pZoneData.m_strZoneFile, 0);
        } else {
          logE('Slideshow - invalid slideshow format: "$filePath".');
        }
      } catch (e) {
        logE('Slideshow - image file: "$filePath" throw exception; Error: $e.');
      }
    } else {
      if (File(filePath).existsSync()) {
        imageUrls.add(filePath);
      } else {
        logE('''Slideshow - image file: "$filePath" not found.''');
      }
    }
  }

  Future<void> preloadImages() async {
    for (var imageFile in imageUrls) {
      if (context.mounted) {
        await precacheImage(FileImage(File(imageFile)), context);
      }
    }
  }

  @override
  void dispose() {
    shouldExit = true;
    _timer?.cancel();
    _transitionController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    //logD(
    //    'Slideshow - rect size: (${widget.rect.width} x ${widget.rect.height})');
    if (imageUrls.isEmpty) {
      if (_slideShowData != null && _slideShowData!.strBGFile.isNotEmpty) {
        String bgImageFilePath = Utils.getFilePath(
            _slideShowData!.strBGFile, cIMAGETYPE, cDCMSINGLEIMAGETYPE, null);
        return Image.file(
          File(bgImageFilePath),
          width: widget.rect.width,
          height: widget.rect.height,
          fit: BoxFit.cover,
          errorBuilder: (context, error, stackTrace) {
            return Container(
              color: _slideShowData != null
                  ? Utils.fromRGB(_slideShowData!.crBGColor)
                  : Colors.black,
            );
          },
        );
      } else {
        return Container(
          color: _slideShowData != null
              ? Utils.fromRGB(_slideShowData!.crBGColor)
              : Colors.black,
        );
      }
    }

    final fit = (_slideShowData != null && _slideShowData!.bAspectRatio)
        ? BoxFit.contain
        : BoxFit.fill;
    final bool showTransition = _previousIndex != null &&
        _previousIndex! < imageUrls.length &&
        _effect != SlideshowEffect.none;

    return ClipRRect(
        borderRadius: BorderRadius.zero,
        child: imageUrls.length > 1
            ? SizedBox(
                width: widget.rect.width,
                height: widget.rect.height,
                child: showTransition
                    ? SlideshowTransition(
                        oldImagePath: imageUrls[_previousIndex!],
                        newImagePath: imageUrls[_currentIndex],
                        effect: _effect,
                        animation: _transitionController,
                        fit: fit,
                      )
                    : Image.file(
                        File(imageUrls[_currentIndex]),
                        fit: fit,
                        width: widget.rect.width,
                        height: widget.rect.height,
                        gaplessPlayback: true,
                        errorBuilder: (context, error, stackTrace) {
                          logE(
                              '''Slideshow - show image file: "${imageUrls[_currentIndex]}" failed, error: $error, stackTrace: $stackTrace.''');
                          return Container(
                            color: _slideShowData != null
                                ? Utils.fromRGB(_slideShowData!.crBGColor)
                                : Colors.black,
                          );
                        },
                      ),
              )
            : FadeInImage(
                placeholder: Image.memory(kTransparentImage).image,
                image: FileImage(File(imageUrls[_currentIndex])),
                fit: (_slideShowData != null && _slideShowData!.bAspectRatio)
                    ? BoxFit.contain
                    : BoxFit.fill,
                width: widget.rect.width,
                height: widget.rect.height,
                imageErrorBuilder: (context, error, stackTrace) {
                  logE(
                      '''Slideshow - show image file: "${imageUrls[_currentIndex]}" failed, error: $error, stackTrace: $stackTrace.''');
                  return Container(
                    color: _slideShowData != null
                        ? Utils.fromRGB(_slideShowData!.crBGColor)
                        : Colors.black,
                  );
                },
              ));
  }
}
