part of '../tile_map_adapter.dart';

extension _TileMapCameraMotion on _TileMapWidgetState {
  void _cancelActiveCameraAnimation() {
    _activeCameraTween = null;
    if (_cameraAnimController.isAnimating) {
      _cameraAnimController.stop();
    }
  }

  void _cancelActivePuckAnimation() {
    _activePuckTween = null;
    if (_puckAnimController.isAnimating) {
      _puckAnimController.stop();
    }
  }

  void _exitNavigationFollowFor2DCommand() {
    final activeToken = _activeNavFollowToken;
    if (activeToken != null) {
      _releasedFollowToken = math.max(_releasedFollowToken, activeToken);
      _activeNavFollowToken = null;
    }
  }

  void _handleSyncNavigationFrame(NavigationFrameUpdate frame) {
    if (!mounted) return;
    if (frame.frameSeq <= _lastAppliedNavFrameSeq) {
      return;
    }
    _lastAppliedNavFrameSeq = frame.frameSeq;

    final prog = frame.polylineProgress;
    if (prog != null) {
      _navProgressNotifier.value = _RenderedPolylineProgress(
        polylineId: prog.polylineId,
        passedSegmentIndex: prog.passedSegmentIndex,
        displaySplitPoint: _toDisplay(prog.splitPoint),
        passedColor: prog.passedColor,
      );
      if (_activeNavPolylineIdNotifier.value != prog.polylineId) {
        _activeNavPolylineIdNotifier.value = prog.polylineId;
      }
    }

    final puck = frame.puck;
    if (puck != null) {
      _updateNavigationPuck(puck);
    }

    final cam = frame.camera;
    if (cam != null && frame.followToken > _releasedFollowToken) {
      _activeNavFollowToken = frame.followToken;
      _applyNavigationFollowCamera(cam);
    }
  }

  void _handleClearNavigationSession({
    required int clearSeq,
    String? polylineId,
  }) {
    _lastAppliedNavFrameSeq = math.max(_lastAppliedNavFrameSeq, clearSeq);
    final activeToken = _activeNavFollowToken;
    if (activeToken != null) {
      _releasedFollowToken = math.max(_releasedFollowToken, activeToken);
      _activeNavFollowToken = null;
    }
    _cancelActiveCameraAnimation();
    _cancelActivePuckAnimation();
    _navPuckNotifier.value = null;

    if (polylineId == null ||
        _navProgressNotifier.value?.polylineId == polylineId) {
      _navProgressNotifier.value = null;
      _activeNavPolylineIdNotifier.value = null;
    }
  }

  void _updateNavigationPuck(NavigationPuckState puck) {
    if (!puck.visible) {
      _cancelActivePuckAnimation();
      _navPuckNotifier.value = null;
      return;
    }
    final targetDisplay = _toDisplay(puck.position);
    final current = _navPuckNotifier.value;
    if (current == null || puck.duration <= Duration.zero) {
      _cancelActivePuckAnimation();
      _navPuckNotifier.value = _RenderedNavPuck(
        displayPosition: targetDisplay,
        heading: puck.heading,
      );
      return;
    }

    _cancelActivePuckAnimation();
    final deltaHeading = _shortestAngleDelta(current.heading, puck.heading);
    _activePuckTween = _NavPuckTween(
      startLat: current.displayPosition.latitude,
      startLng: current.displayPosition.longitude,
      endLat: targetDisplay.latitude,
      endLng: targetDisplay.longitude,
      startHeading: current.heading,
      headingDelta: deltaHeading,
      endHeading: puck.heading,
    );
    _puckAnimController.duration = puck.duration;
    _puckAnimController.forward(from: 0.0);
  }

  void _onPuckAnimationTick() {
    final tween = _activePuckTween;
    if (tween == null || !mounted) return;
    final t = _puckAnimController.value;
    _navPuckNotifier.value = _RenderedNavPuck(
      displayPosition: ll.LatLng(
        tween.startLat + (tween.endLat - tween.startLat) * t,
        tween.startLng + (tween.endLng - tween.startLng) * t,
      ),
      heading: (tween.startHeading + tween.headingDelta * t) % 360.0,
    );
  }

  void _onPuckAnimationStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    final tween = _activePuckTween;
    if (tween == null || !mounted) return;
    _activePuckTween = null;
    _navPuckNotifier.value = _RenderedNavPuck(
      displayPosition: ll.LatLng(tween.endLat, tween.endLng),
      heading: tween.endHeading,
    );
  }

  void _applyNavigationFollowCamera(NavigationCameraTarget cam) {
    final displayPuck = _toDisplay(cam.target);
    final targetZoom = cam.zoom;
    final targetRotation = -cam.bearing;
    var cameraCenter = displayPuck;

    try {
      final currentCam = _mapController.camera;
      final crs = currentCam.crs;
      final viewportHeight = currentCam.nonRotatedSize.height > 0
          ? currentCam.nonRotatedSize.height
          : 640.0;
      final effectiveBottom = math.max(
        cam.bottomObstructionPx,
        widget.attributionBottomInset,
      );
      final effectiveHeight = math.max(
        120.0,
        viewportHeight - cam.topObstructionPx - effectiveBottom,
      );

      final double lookAheadPx;
      if (cam.lookAheadMetersOverride != null) {
        final latRad = displayPuck.latitude * math.pi / 180.0;
        final metersPerPx = math.max(
          1e-4,
          (156543.03392 * math.cos(latRad)) /
              math.pow(2.0, targetZoom).toDouble(),
        );
        lookAheadPx = cam.lookAheadMetersOverride! / metersPerPx;
      } else {
        lookAheadPx = effectiveHeight * cam.lookAheadScreenRatio;
      }

      final verticalShiftPx = (effectiveBottom - cam.topObstructionPx) * 0.5;
      final forwardShiftPx = lookAheadPx - verticalShiftPx;
      if (forwardShiftPx.abs() > 0.5) {
        final projected = crs.latLngToOffset(displayPuck, targetZoom);
        final rad = cam.bearing * math.pi / 180.0;
        final shifted = Offset(
          projected.dx + forwardShiftPx * math.sin(rad),
          projected.dy - forwardShiftPx * math.cos(rad),
        );
        cameraCenter = crs.offsetToLatLng(shifted, targetZoom);
      }
    } catch (_) {
      cameraCenter = displayPuck;
    }

    _startSmoothCameraTransition(
      targetCenter: cameraCenter,
      targetZoom: targetZoom,
      targetRotation: targetRotation,
      animated: cam.duration > Duration.zero,
      customDuration: cam.duration,
      curve: Curves.linear,
      isNavigationFollow: true,
    );
  }

  void _startSmoothCameraTransition({
    required ll.LatLng targetCenter,
    required double targetZoom,
    required double? targetRotation,
    required bool animated,
    Duration customDuration = const Duration(milliseconds: 260),
    Curve curve = Curves.easeOutCubic,
    bool isNavigationFollow = false,
  }) {
    if (!isNavigationFollow) {
      _exitNavigationFollowFor2DCommand();
    }
    _cancelActiveCameraAnimation();
    if (!mounted) return;

    fmap.MapCamera currentCam;
    try {
      currentCam = _mapController.camera;
    } catch (_) {
      return;
    }

    final effectiveEndRotation = targetRotation ?? currentCam.rotation;
    if (!animated) {
      if (targetRotation != null) {
        _mapController.moveAndRotate(
          targetCenter,
          targetZoom,
          effectiveEndRotation,
        );
      } else {
        _mapController.move(targetCenter, targetZoom);
      }
      if (!isNavigationFollow) {
        _emitProgrammaticCameraMoveEnd();
      }
      return;
    }

    final crs = currentCam.crs;
    final startWorld = crs.latLngToOffset(currentCam.center, 0.0);
    final endWorld = crs.latLngToOffset(targetCenter, 0.0);
    final screenScale = math.pow(2.0, currentCam.zoom).toDouble();
    final approxScreenDist = (endWorld - startWorld).distance * screenScale;
    final zoomDelta = (targetZoom - currentCam.zoom).abs();
    final rotDelta = _shortestAngleDelta(
      currentCam.rotation,
      effectiveEndRotation,
    );

    // 原地微小变动直接一步落盘，避免空跑动画
    if (approxScreenDist < 0.5 && zoomDelta < 0.002 && rotDelta.abs() < 0.05) {
      if (targetRotation != null) {
        _mapController.moveAndRotate(
          targetCenter,
          targetZoom,
          effectiveEndRotation,
        );
      } else {
        _mapController.move(targetCenter, targetZoom);
      }
      if (!isNavigationFollow) {
        _emitProgrammaticCameraMoveEnd();
      }
      return;
    }

    _activeCameraTween = _TileCameraTween(
      crs: crs,
      startWorldAtZ0: startWorld,
      endWorldAtZ0: endWorld,
      endCenter: targetCenter,
      startZoom: currentCam.zoom,
      endZoom: targetZoom,
      startRotation: currentCam.rotation,
      rotationDelta: rotDelta,
      endRotation: effectiveEndRotation,
      applyRotation: targetRotation != null || rotDelta.abs() >= 0.05,
      curve: curve,
      isNavigationFollow: isNavigationFollow,
    );
    _cameraAnimController.duration = customDuration;
    _cameraAnimController.forward(from: 0.0);
  }

  static double _shortestAngleDelta(double fromDeg, double toDeg) {
    var delta = (toDeg - fromDeg) % 360.0;
    if (delta > 180.0) delta -= 360.0;
    if (delta < -180.0) delta += 360.0;
    return delta;
  }

  void _onCameraAnimationTick() {
    final tween = _activeCameraTween;
    if (tween == null || !mounted) return;

    final t = tween.curve.transform(_cameraAnimController.value);
    final z = tween.startZoom + (tween.endZoom - tween.startZoom) * t;

    // 跨缩放平移时按屏幕尺度指数插值空间进度，消除先平移冲过头再缩放的弧线漂移
    final double spatialT;
    if ((tween.endZoom - tween.startZoom).abs() <= 0.05) {
      spatialT = t;
    } else {
      final s0 = math.pow(2.0, -tween.startZoom).toDouble();
      final s1 = math.pow(2.0, -tween.endZoom).toDouble();
      final sz = math.pow(2.0, -z).toDouble();
      spatialT = ((s0 - sz) / (s0 - s1)).clamp(0.0, 1.0);
    }

    final worldPos = Offset(
      tween.startWorldAtZ0.dx +
          (tween.endWorldAtZ0.dx - tween.startWorldAtZ0.dx) * spatialT,
      tween.startWorldAtZ0.dy +
          (tween.endWorldAtZ0.dy - tween.startWorldAtZ0.dy) * spatialT,
    );
    final center = tween.crs.offsetToLatLng(worldPos, 0.0);

    if (tween.applyRotation) {
      final rot = tween.startRotation + tween.rotationDelta * t;
      _mapController.moveAndRotate(center, z, rot);
    } else {
      _mapController.move(center, z);
    }
  }

  void _onCameraAnimationStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    final tween = _activeCameraTween;
    if (tween == null || !mounted) return;
    _activeCameraTween = null;

    if (tween.applyRotation) {
      _mapController.moveAndRotate(
        tween.endCenter,
        tween.endZoom,
        tween.endRotation,
      );
    } else {
      _mapController.move(tween.endCenter, tween.endZoom);
    }
    if (!tween.isNavigationFollow) {
      _emitProgrammaticCameraMoveEnd();
    }
  }
}

class _TileCameraTween {
  final fmap.Crs crs;
  final Offset startWorldAtZ0;
  final Offset endWorldAtZ0;
  final ll.LatLng endCenter;
  final double startZoom;
  final double endZoom;
  final double startRotation;
  final double rotationDelta;
  final double endRotation;
  final bool applyRotation;
  final Curve curve;
  final bool isNavigationFollow;

  const _TileCameraTween({
    required this.crs,
    required this.startWorldAtZ0,
    required this.endWorldAtZ0,
    required this.endCenter,
    required this.startZoom,
    required this.endZoom,
    required this.startRotation,
    required this.rotationDelta,
    required this.endRotation,
    required this.applyRotation,
    this.curve = Curves.easeOutCubic,
    this.isNavigationFollow = false,
  });
}

class _NavPuckTween {
  final double startLat;
  final double startLng;
  final double endLat;
  final double endLng;
  final double startHeading;
  final double headingDelta;
  final double endHeading;

  const _NavPuckTween({
    required this.startLat,
    required this.startLng,
    required this.endLat,
    required this.endLng,
    required this.startHeading,
    required this.headingDelta,
    required this.endHeading,
  });
}

@immutable
class _RenderedNavPuck {
  final ll.LatLng displayPosition;
  final double heading;

  const _RenderedNavPuck({
    required this.displayPosition,
    required this.heading,
  });
}

@immutable
class _RenderedPolylineProgress {
  final String polylineId;
  final int passedSegmentIndex;
  final ll.LatLng displaySplitPoint;
  final Color passedColor;

  const _RenderedPolylineProgress({
    required this.polylineId,
    required this.passedSegmentIndex,
    required this.displaySplitPoint,
    required this.passedColor,
  });
}

