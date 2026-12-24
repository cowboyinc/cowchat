import type { SVGProps } from 'react'

/* The three Gallop icons the page draws, copied from @cowboyinc/gallop-foundations 0.7.0 (dist/index.mjs) with the same
   viewBox and paths, since the site cannot install the package from Cowboy's private registry. Each is decorative, so it is
   hidden from assistive technology unless a caller says otherwise. */

type IconProps = SVGProps<SVGSVGElement>

const icon = (viewBox: string, path: SVGProps<SVGPathElement>) =>
  function GallopIcon(props: IconProps) {
    return <svg viewBox={viewBox} fill="none" aria-hidden="true" {...props}><path {...path} /></svg>
  }

export const Checkmark = icon('0 0 24 24', { fill: 'currentColor', fillRule: 'evenodd', clipRule: 'evenodd', d: 'M19.3209 4.24472C20.0142 4.69807 20.2088 5.62768 19.7555 6.32105L11.2555 19.321C10.9972 19.7161 10.5681 19.9665 10.0971 19.997C9.62613 20.0276 9.16825 19.8347 8.86111 19.4764L4.36111 14.2264C3.82198 13.5974 3.89482 12.6504 4.52381 12.1113C5.1528 11.5722 6.09975 11.645 6.63888 12.274L9.83825 16.0066L17.2445 4.6793C17.6979 3.98593 18.6275 3.79136 19.3209 4.24472Z' })

export const Copy = icon('0 0 24 24', { fill: 'currentColor', fillRule: 'evenodd', clipRule: 'evenodd', d: 'M2 4.25C2 3.00736 3.00736 2 4.25 2H13.75C14.9926 2 16 3.00736 16 4.25V8H19.75C20.9926 8 22 9.00736 22 10.25V19.75C22 20.9926 20.9926 22 19.75 22H10.25C9.00736 22 8 20.9926 8 19.75V16H4.25C3.00736 16 2 14.9926 2 13.75V4.25ZM14 8H10.25C9.00736 8 8 9.00736 8 10.25V14H4.25C4.11193 14 4 13.8881 4 13.75V4.25C4 4.11193 4.11193 4 4.25 4H13.75C13.8881 4 14 4.11193 14 4.25V8Z' })

export const Success = icon('0 0 24 24', { fill: 'currentColor', fillRule: 'evenodd', clipRule: 'evenodd', d: 'M12 2C6.47715 2 2 6.47715 2 12C2 17.5228 6.47715 22 12 22C17.5228 22 22 17.5228 22 12C22 6.47715 17.5228 2 12 2ZM15.774 10.1333C16.1237 9.70582 16.0607 9.0758 15.6332 8.72607C15.2058 8.37635 14.5758 8.43935 14.226 8.86679L10.4258 13.5116L9.20711 12.2929C8.81658 11.9024 8.18342 11.9024 7.79289 12.2929C7.40237 12.6834 7.40237 13.3166 7.79289 13.7071L9.79289 15.7071C9.99267 15.9069 10.2676 16.0129 10.5498 15.9988C10.832 15.9847 11.095 15.8519 11.274 15.6333L15.774 10.1333Z' })
