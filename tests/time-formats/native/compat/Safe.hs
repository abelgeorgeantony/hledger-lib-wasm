{-# LANGUAGE PackageImports #-}
module Safe (module S, tailErr, headErr) where
import "safe" Safe as S
import GHC.Stack (HasCallStack)
tailErr :: HasCallStack => [a] -> [a]
tailErr [] = error "tailErr: empty list"
tailErr (_:xs) = xs
headErr :: HasCallStack => [a] -> a
headErr [] = error "headErr: empty list"
headErr (x:_) = x
