# Sample data

The phantoms are **synthetic**. `brainchop_t1.nii.gz` is a public, de-identified sample scan redistributed from BrainChop.

| File | What it is |
|---|---|
| `phantom_t1.nii.gz` | 128³ head phantom at 1.5 mm, RAS+ orientation |
| `brainchop_t1.nii.gz` | A real, de-identified T1-weighted brain scan (256³, 1 mm) from the [BrainChop](https://github.com/neuroneural/brainchop) repository (MIT). Use it to try **AI Segmentation**, which needs real anatomy. |
| `dicom_phantom/` | The same phantom as a 36-slice axial MR series, with **fake** identifiers (`DOE^JANE`, `MRN-0042`, a hospital, physicians, a private tag) and text burned into every image |

The phantom has a bright spot in the **left** hemisphere. In Axial's default (neurological) view it
appears on the left of the screen in both files, which is a quick check that orientation handling works.

To regenerate: `pip install numpy nibabel pydicom pillow && python3 make_sample_data.py`
