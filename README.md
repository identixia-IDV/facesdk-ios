<div align="center">
<img alt="Identixia" src="https://raw.githubusercontent.com/identixia-IDV/identixia-assets/main/brand/logo.png" width="320"/>

<a href="https://identixia.com"><img src="https://img.shields.io/badge/Website-0F766E?style=for-the-badge&logo=googlechrome&logoColor=white" alt="Website" /></a>
<a href="https://docs.identixia.com"><img src="https://img.shields.io/badge/Docs-0F766E?style=for-the-badge&logo=gitbook&logoColor=white" alt="Docs" /></a>
<a href="https://huggingface.co/Identixia"><img src="https://img.shields.io/badge/HuggingFace-FFD21E?style=for-the-badge&logo=huggingface&logoColor=black" alt="Hugging Face" /></a>
<a href="https://playground.identixia.com/"><img src="https://img.shields.io/badge/Playground-0F766E?style=for-the-badge&logo=cloudplayground&logoColor=white" alt="Playground" /></a>
</div>

<div align="center">

# <img src="https://cdn.simpleicons.org/apple/000000" width="32" height="32" alt="" /> Face Recognition and Liveness Detection SDK for iOS | Identixia

</div>

On-device **iOS face recognition SDK** and **face liveness detection SDK** from Identixia. Add face detection, face quality, face templates, one-to-many (1:N) identification, face tracking, passive liveness, and active liveness to a Swift or SwiftUI app. Images stay on the device. Nothing is uploaded to the Identixia cloud.

This repository is the Swift Package Manager release for the built libraries. Each git tag, such as `v1.2.3`, is the package sources for that version. The native binaries (`facefullsdk`, `IxCoreFaceSDK`, `IxPadPlugin`, `FaceDetect`) are attached to the matching GitHub Release — the same role as the `.so` set inside the Android engine AAR.

<p><img src="https://img.shields.io/badge/On--device-0F766E?style=flat-square" alt="On-device" /> <img src="https://img.shields.io/badge/Face%20recognition-0F766E?style=flat-square" alt="Face recognition" /> <img src="https://img.shields.io/badge/Passive%20liveness-0F766E?style=flat-square" alt="Passive liveness" /> <img src="https://img.shields.io/badge/Active%20liveness-0F766E?style=flat-square" alt="Active liveness" /> <img src="https://img.shields.io/badge/1%3AN%20identification-0F766E?style=flat-square" alt="1:N identification" /> <img src="https://img.shields.io/badge/Face%20templates-0F766E?style=flat-square" alt="Face templates" /> <img src="https://img.shields.io/badge/iOS-000000?style=flat-square" alt="iOS" /> <img src="https://img.shields.io/badge/SwiftPM-F05138?style=flat-square" alt="SwiftPM" /> <img src="https://img.shields.io/badge/KYC%20ready-5A6573?style=flat-square" alt="KYC ready" /></p>

> Integration guide: [Face Recognition and Liveness Detection SDK for iOS](https://docs.identixia.com/face-sdk/ios).

## Products

| Product | What it is |
| --- | --- |
| `IdentixiaFaceEngine` | Packed model, inference runtime, detection, quality, recognition templates, passive and active liveness, tracking |
| `IdentixiaFaceCamera` | AVFoundation capture that feeds the engine without building a `UIImage` per frame |
| `IdentixiaFaceUI` | SwiftUI capture, enrolment, verification, and liveness screens |

Current release: **1.2.3**. Ask for the top layer you need; each product pulls in the one below it.

## Install

```swift
dependencies: [
    .package(url: "https://github.com/identixia-IDV/facesdk-ios.git", from: "1.2.3")
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "IdentixiaFaceUI", package: "facesdk-ios")
        ]
    )
]
```

Use a physical iPhone. The engine is native `arm64` and the camera sample does not run in the Simulator.

## Licence

A key is bound to one bundle identifier. Contact [Identixia](https://identixia.com) for evaluation and production keys.
