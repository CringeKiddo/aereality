# NeuFlow model goes here

Put the ONNX export of NeuFlow v2 (Sintel weights) in this folder, **exactly** named:

    neuflow_sintel.onnx            <- one file (runs at the size it was exported at)

Optional, only if you export one file per quality tier with the input size baked in:

    neuflow_sintel_256.onnx   neuflow_sintel_384.onnx   neuflow_sintel_512.onnx

Rules the app relies on (it checks them when it loads the model and says so in plain English if they are broken):
  * two inputs `[1,3,H,W]` (current frame, previous frame) **or** one input `[1,6,H,W]`; float32 or float16; values 0..255 (NeuFlow divides by 255 itself); RGB
  * H and W multiples of 16
  * one output `[1,2,H,W]` (or `[1,H,W,2]`) = flow in pixels of the input

When you replace the model with a different export, change `NeuFlowModel.revision` in `lib/neuflow_bridge.dart` so phones refresh their copy.
Do NOT commit the `.pth` checkpoints; they are not used.
